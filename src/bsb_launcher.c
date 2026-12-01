/* SPDX-License-Identifier: Apache-2.0 */
/* GUI launcher that runs et_bridge.exe alongside BeyondHID.exe. */
#include "win_cmdline.h"

#include <stdio.h>
#include <wchar.h>
#include <windows.h>

#define UTILITY_EXE   L"BeyondHID.exe"
#define ET_BRIDGE_REL L"eyetracking\\ETClient\\et_bridge.exe"
#define WIN_PATH_CAP  4096u
#define CMDLINE_CAP   32767u

static void log_msg(const char *msg)
{
    fputs(msg, stderr);
    OutputDebugStringA(msg);
}

static void log_error(const char *operation, DWORD error)
{
    char buf[160];
    snprintf(buf, sizeof(buf), "bsb_launcher: %s failed (error %lu)\n", operation, error);
    log_msg(buf);
}

static HANDLE create_kill_job(void)
{
    HANDLE job = CreateJobObjectW(NULL, NULL);
    if (!job) {
        log_error("CreateJobObjectW", GetLastError());
        return NULL;
    }
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION info = {0};
    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info, sizeof(info))) {
        log_error("SetInformationJobObject", GetLastError());
        CloseHandle(job);
        return NULL;
    }
    return job;
}

static int spawn_in_job(HANDLE job,
                        const wchar_t *app,
                        wchar_t *cmdline,
                        DWORD flags,
                        const wchar_t *cwd,
                        int require_job,
                        PROCESS_INFORMATION *out)
{
    STARTUPINFOW si = {0};
    si.cb = sizeof(si);
    DWORD create_flags = flags | (job ? CREATE_SUSPENDED : 0u);
    if (!CreateProcessW(app, cmdline, NULL, NULL, FALSE, create_flags, NULL, cwd, &si, out))
        return 0;
    if (job) {
        DWORD err = ERROR_SUCCESS;
        if (!AssignProcessToJobObject(job, out->hProcess)) {
            DWORD assign_err = GetLastError();
            log_error("AssignProcessToJobObject", assign_err);
            if (require_job)
                err = assign_err;
        }
        if (err == ERROR_SUCCESS && ResumeThread(out->hThread) == (DWORD)-1) {
            err = GetLastError();
            log_error("ResumeThread", err);
        }
        if (err != ERROR_SUCCESS) {
            TerminateProcess(out->hProcess, 1);
            WaitForSingleObject(out->hProcess, 2000);
            CloseHandle(out->hThread);
            CloseHandle(out->hProcess);
            *out = (PROCESS_INFORMATION){0};
            SetLastError(err);
            return 0;
        }
    }
    CloseHandle(out->hThread);
    out->hThread = NULL;
    return 1;
}

static HANDLE make_stop_event(void)
{
    wchar_t name[96];
    int len = swprintf(name, ARRAYSIZE(name), L"Local\\bsb_et_stop_%lu_%llu",
                       GetCurrentProcessId(), (unsigned long long)GetTickCount64());
    if (len < 0 || (size_t)len >= ARRAYSIZE(name)) {
        log_msg("bsb_launcher: stop event name is too long\n");
        return NULL;
    }
    HANDLE stop = CreateEventW(NULL, TRUE, FALSE, name);
    if (!stop) {
        log_error("CreateEventW (child stop)", GetLastError());
        return NULL;
    }
    if (!SetEnvironmentVariableW(L"BSB_ET_STOP_EVENT", name)) {
        log_error("SetEnvironmentVariableW (child stop)", GetLastError());
        CloseHandle(stop);
        return NULL;
    }
    return stop;
}

static void stop_et_bridge(HANDLE process, HANDLE stop)
{
    if (!SetEvent(stop))
        log_error("SetEvent (bridge stop)", GetLastError());

    DWORD result = WaitForSingleObject(process, 2000);
    if (result == WAIT_TIMEOUT) {
        if (!TerminateProcess(process, 1))
            log_error("TerminateProcess (bridge)", GetLastError());
        else
            WaitForSingleObject(process, 2000);
    } else if (result == WAIT_FAILED) {
        log_error("WaitForSingleObject (bridge)", GetLastError());
    }
}

int wmain(int argc, wchar_t **argv)
{
    static wchar_t dir[WIN_PATH_CAP];
    static wchar_t bridge_path[WIN_PATH_CAP];
    static wchar_t app_path[WIN_PATH_CAP];
    static wchar_t cmdline[CMDLINE_CAP];

    DWORD len = GetModuleFileNameW(NULL, dir, ARRAYSIZE(dir));
    if (len == 0) {
        log_error("GetModuleFileNameW", GetLastError());
        return 1;
    }
    if (len >= ARRAYSIZE(dir)) {
        log_msg("bsb_launcher: launcher path is too long\n");
        return 1;
    }
    wchar_t *slash = wcsrchr(dir, L'\\');
    if (!slash) {
        log_msg("bsb_launcher: launcher path has no directory\n");
        return 1;
    }
    slash[1] = L'\0'; /* Preserve a drive-root working directory such as C:\. */

    int app_len = swprintf(app_path, ARRAYSIZE(app_path), L"%ls%ls", dir, UTILITY_EXE);
    if (app_len < 0 || (size_t)app_len >= ARRAYSIZE(app_path)) {
        log_msg("bsb_launcher: utility path is too long\n");
        return 1;
    }
    size_t pos = 0;
    cmdline[0] = L'\0';
    for (int i = 0; i < argc; ++i) {
        const wchar_t *arg = i == 0 ? app_path : argv[i];
        if (bsb_append_win_arg_w(cmdline, ARRAYSIZE(cmdline), &pos, arg, i != 0) < 0) {
            log_msg("bsb_launcher: utility command line is too long\n");
            return 1;
        }
    }

    HANDLE job = create_kill_job();
    HANDLE stop = NULL;
    PROCESS_INFORMATION bridge = {0};
    int bridge_len = swprintf(bridge_path, ARRAYSIZE(bridge_path), L"%ls%ls", dir, ET_BRIDGE_REL);
    if (bridge_len < 0 || (size_t)bridge_len >= ARRAYSIZE(bridge_path)) {
        log_msg("bsb_launcher: bridge path is too long\n");
    } else if (!job) {
        log_msg("bsb_launcher: skipping et_bridge.exe because Job Object setup failed\n");
    } else if ((stop = make_stop_event()) != NULL) {
        if (!spawn_in_job(job, bridge_path, NULL, CREATE_NO_WINDOW, dir, 1, &bridge))
            log_error("spawn_in_job (et_bridge.exe)", GetLastError());
        if (!SetEnvironmentVariableW(L"BSB_ET_STOP_EVENT", NULL))
            log_error("clearing BSB_ET_STOP_EVENT", GetLastError());
    }

    DWORD exit_code = 1;
    PROCESS_INFORMATION app = {0};
    if (!spawn_in_job(job, app_path, cmdline, 0, dir, 0, &app)) {
        log_error("launching BeyondHID.exe", GetLastError());
    } else {
        int bridge_running = bridge.hProcess != NULL;
        for (;;) {
            HANDLE waits[2] = {app.hProcess, bridge.hProcess};
            DWORD count = bridge_running ? 2u : 1u;
            DWORD w = WaitForMultipleObjects(count, waits, FALSE, INFINITE);
            if (w == WAIT_OBJECT_0) {
                DWORD code;
                if (GetExitCodeProcess(app.hProcess, &code))
                    exit_code = code;
                else
                    log_error("GetExitCodeProcess (utility)", GetLastError());
                break;
            }
            if (bridge_running && w == WAIT_OBJECT_0 + 1) {
                DWORD bcode = 0;
                if (GetExitCodeProcess(bridge.hProcess, &bcode) && bcode != 0) {
                    char msg[128];
                    snprintf(msg, sizeof(msg),
                             "bsb_launcher: et_bridge.exe exited early (code %lu)\n", bcode);
                    log_msg(msg);
                }
                CloseHandle(bridge.hProcess);
                bridge.hProcess = NULL;
                bridge_running = 0;
                continue;
            }
            log_error("WaitForMultipleObjects", GetLastError());
            break;
        }
        CloseHandle(app.hProcess);
    }

    if (bridge.hProcess) {
        stop_et_bridge(bridge.hProcess, stop);
        CloseHandle(bridge.hProcess);
    }
    if (stop)
        CloseHandle(stop);
    if (job)
        CloseHandle(job);
    return (int)exit_code;
}
