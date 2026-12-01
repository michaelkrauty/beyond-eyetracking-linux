/* SPDX-License-Identifier: Apache-2.0 */
/* Relay the utility's VRCFTMemmapData gaze section to a Wine/Linux shared file. */
#include "et_bridge_logic.h"

#include <stdio.h>
#include <wchar.h>
#include <windows.h>

#define SECTION_VRCFT     L"VRCFTMemmapData"
#define MUTEX_NAME        L"Local\\bsb_et_bridge_singleton"
#define PATH_CAP          4096u
#define SHARE_MODE        (FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)

#define POLL_INTERVAL_MS    5u
#define RECONNECT_MS        250u

/*
 * First 52 bytes of the VRCFTMemmapData shared-memory IPC layout.
 * The producer section has no sequence lock, so reading timestamp before
 * and after memcpy is best-effort rather than a strict atomic snapshot.
 */
typedef struct {
    float   unused_eyes[6];
    float   combined_x;
    float   combined_y;
    float   combined_z;
    float   unused_conf;
    int64_t timestamp;
    int32_t is_valid;
} VendorGazePrefix;

#define VENDOR_PREFIX_SIZE (offsetof(VendorGazePrefix, is_valid) + sizeof(int32_t))
_Static_assert(VENDOR_PREFIX_SIZE == 52, "VendorGazePrefix active bytes must be 52");
_Static_assert(offsetof(VendorGazePrefix, combined_x) == 24, "combined_x offset mismatch");
_Static_assert(offsetof(VendorGazePrefix, timestamp) == 40, "timestamp offset mismatch");
_Static_assert(offsetof(VendorGazePrefix, is_valid) == 48, "is_valid offset mismatch");

typedef struct {
    HANDLE handle;
    const unsigned char *view;
} GazeSource;

static void log_msg(const char *msg)
{
    fputs(msg, stderr);
    OutputDebugStringA(msg);
}

static void log_error(const char *operation, DWORD error)
{
    char buf[160];
    snprintf(buf, sizeof(buf), "et_bridge: %s failed (error %lu)\n", operation, error);
    log_msg(buf);
}

/* Return 1 for a nonempty value, 0 if unset/empty, or -1 on error. */
static int read_env(const wchar_t *name, wchar_t *value, DWORD cap)
{
    SetLastError(ERROR_SUCCESS);
    DWORD len = GetEnvironmentVariableW(name, value, cap);
    if (len == 0) {
        DWORD error = GetLastError();
        if (error == ERROR_ENVVAR_NOT_FOUND || error == ERROR_SUCCESS)
            return 0;
        log_error("GetEnvironmentVariableW", error);
        return -1;
    }
    if (len >= cap) {
        log_msg("et_bridge: environment value exceeds path buffer\n");
        return -1;
    }
    return 1;
}

static int resolve_bridge_path(wchar_t dest[PATH_CAP])
{
    return read_env(L"BSB_ET_BRIDGE_PATH", dest, PATH_CAP) == 1;
}

/*
 * Verify that an existing destination file is a bridge file we created before
 * replacing it, so a misconfigured BSB_ET_BRIDGE_PATH never clobbers unrelated
 * user files. Returns 2 if absent, 1 if a recognized bridge file, or 0 if
 * unsafe to overwrite.
 */
static int dest_is_safe_to_replace(const wchar_t *dest)
{
    HANDLE h = CreateFileW(dest, GENERIC_READ, SHARE_MODE, NULL, OPEN_EXISTING,
                           FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD err = GetLastError();
        if (err == ERROR_FILE_NOT_FOUND)
            return 2;
        log_error("CreateFileW (check destination)", err);
        return 0;
    }

    BY_HANDLE_FILE_INFORMATION info;
    LARGE_INTEGER size = {0};
    uint32_t hdr[2] = {0, 0};
    DWORD nread = 0;
    int ok = GetFileInformationByHandle(h, &info) &&
             (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) == 0 &&
             GetFileSizeEx(h, &size) &&
             size.QuadPart >= 0 &&
             ReadFile(h, hdr, sizeof(hdr), &nread, NULL) &&
             nread == sizeof(hdr) &&
             bsb_bridge_header_matches((uint64_t)size.QuadPart, hdr[0], hdr[1]);
    CloseHandle(h);
    if (!ok)
        log_msg("et_bridge: refusing to overwrite unrecognized file at destination path (remove stale cache file if corrupted)\n");
    return ok;
}

/*
 * Publish an initialized bridge inode via atomic rename while retaining the
 * open handle, so mapping writes only to the inode created by this process.
 * The destination directory must be trusted.
 */
static int publish_bridge(const wchar_t *dest, uint64_t generation, HANDLE *out_file)
{
    *out_file = INVALID_HANDLE_VALUE;
    int dest_state = dest_is_safe_to_replace(dest);
    if (!dest_state)
        return 0;

    wchar_t tmp_path[PATH_CAP];
    int len = swprintf(tmp_path, PATH_CAP, L"%ls.tmp.%lu.%llu",
                       dest, GetCurrentProcessId(), (unsigned long long)GetTickCount64());
    if (len < 0 || (size_t)len >= PATH_CAP) {
        log_msg("et_bridge: temporary bridge path is too long\n");
        return 0;
    }

    HANDLE tmp = CreateFileW(tmp_path, GENERIC_READ | GENERIC_WRITE, SHARE_MODE,
                             NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (tmp == INVALID_HANDLE_VALUE) {
        log_error("CreateFileW (temporary bridge)", GetLastError());
        return 0;
    }

    BsbBridgeFile init_buf;
    bsb_bridge_init_buffer(&init_buf, generation);
    DWORD written;
    int ready = 0;
    if (!WriteFile(tmp, &init_buf, sizeof(init_buf), &written, NULL)) {
        log_error("WriteFile (temporary bridge)", GetLastError());
    } else if (written != sizeof(init_buf)) {
        log_msg("et_bridge: short write to temporary bridge\n");
    } else if (!FlushFileBuffers(tmp)) {
        log_error("FlushFileBuffers (temporary bridge)", GetLastError());
    } else {
        ready = 1;
    }
    if (ready) {
        DWORD move_flags = (dest_state == 2) ? 0u : MOVEFILE_REPLACE_EXISTING;
        if (MoveFileExW(tmp_path, dest, move_flags)) {
            *out_file = tmp;
            return 1;
        }
        log_error("MoveFileExW (publish bridge)", GetLastError());
    }
    CloseHandle(tmp);
    if (!DeleteFileW(tmp_path))
        log_error("DeleteFileW (temporary bridge)", GetLastError());
    return 0;
}

static HANDLE open_stop_event(void)
{
    wchar_t name[PATH_CAP];
    int have_name = read_env(L"BSB_ET_STOP_EVENT", name, PATH_CAP);
    if (have_name < 0)
        return NULL;
    HANDLE stop = have_name ? OpenEventW(SYNCHRONIZE, FALSE, name)
                            : CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!stop)
        log_error(have_name ? "OpenEventW (stop)" : "CreateEventW (stop)", GetLastError());
    return stop;
}

static void close_source(GazeSource *src)
{
    if (src->view)
        UnmapViewOfFile(src->view);
    if (src->handle)
        CloseHandle(src->handle);
    *src = (GazeSource){0};
}

static int open_source(GazeSource *src, int *logged_err)
{
    HANDLE handle = OpenFileMappingW(FILE_MAP_READ, FALSE, SECTION_VRCFT);
    if (!handle) {
        DWORD err = GetLastError();
        if (err != ERROR_FILE_NOT_FOUND && !*logged_err) {
            log_error("OpenFileMappingW (source)", err);
            *logged_err = 1;
        }
        return 0;
    }
    const unsigned char *view = MapViewOfFile(handle, FILE_MAP_READ, 0, 0, VENDOR_PREFIX_SIZE);
    if (!view) {
        if (!*logged_err) {
            log_error("MapViewOfFile (source)", GetLastError());
            *logged_err = 1;
        }
        CloseHandle(handle);
        return 0;
    }

    *logged_err = 0;
    src->handle = handle;
    src->view = view;
    return 1;
}

static int read_source(const GazeSource *src, VendorGazePrefix *sample)
{
    const int64_t *timestamp = (const int64_t *)(src->view + offsetof(VendorGazePrefix, timestamp));
    for (unsigned attempt = 0; attempt < 4; ++attempt) {
        int64_t before = __atomic_load_n(timestamp, __ATOMIC_ACQUIRE);
        memcpy(sample, src->view, VENDOR_PREFIX_SIZE);
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        int64_t after = __atomic_load_n(timestamp, __ATOMIC_RELAXED);
        if (before == after && sample->timestamp == after)
            return 1;
    }
    return 0;
}

static int relay(HANDLE stop, BsbBridgeFile *dst)
{
    GazeSource src = {0};
    BsbRelayState state = {0};
    int logged_err = 0;
    ULONGLONG last_open_ms = GetTickCount64() - RECONNECT_MS;
    int exit_code = 1;

    for (;;) {
        DWORD wait_result = WaitForSingleObject(stop, POLL_INTERVAL_MS);
        if (wait_result == WAIT_OBJECT_0) {
            BsbGazeWire invalid = {0};
            bsb_bridge_write(dst, &invalid);
            if (!FlushViewOfFile(dst, sizeof(*dst)))
                log_error("FlushViewOfFile", GetLastError());
            exit_code = 0;
            break;
        }
        if (wait_result == WAIT_FAILED) {
            log_error("WaitForSingleObject (stop)", GetLastError());
            break;
        }
        if (wait_result != WAIT_TIMEOUT) {
            log_msg("et_bridge: unexpected stop wait result\n");
            break;
        }

        ULONGLONG now_ms = GetTickCount64();
        if (!src.view && now_ms - last_open_ms >= RECONNECT_MS) {
            last_open_ms = now_ms;
            if (open_source(&src, &logged_err))
                bsb_relay_reset_source(&state, now_ms);
        }

        if (!src.view)
            continue;

        VendorGazePrefix sample = {0};
        int sample_ok = read_source(&src, &sample);
        BsbGazeWire wire = {0};
        int should_write = 0;
        int should_reopen = 0;
        bsb_relay_step(&state, sample_ok, sample.timestamp, sample.is_valid,
                       sample.combined_x, sample.combined_y, sample.combined_z,
                       now_ms, &wire, &should_write, &should_reopen);
        if (should_write)
            bsb_bridge_write(dst, &wire);
        if (should_reopen) {
            close_source(&src);
            last_open_ms = now_ms;
            if (open_source(&src, &logged_err))
                bsb_relay_reset_source(&state, now_ms);
        }
    }

    close_source(&src);
    return exit_code;
}

int wmain(void)
{
    HANDLE stop = open_stop_event();
    HANDLE mutex = NULL;
    HANDLE hFile = INVALID_HANDLE_VALUE;
    HANDLE mapping = NULL;
    BsbBridgeFile *dst = NULL;
    int owns_mutex = 0;
    int exit_code = 1;
    if (!stop)
        goto cleanup;

    mutex = CreateMutexW(NULL, FALSE, MUTEX_NAME);
    if (!mutex) {
        log_error("CreateMutexW", GetLastError());
        goto cleanup;
    }
    HANDLE wait_objs[2] = {stop, mutex};
    DWORD wait_res = WaitForMultipleObjects(2, wait_objs, FALSE, INFINITE);
    if (wait_res == WAIT_OBJECT_0) {
        exit_code = 0;
        goto cleanup;
    }
    if (wait_res != WAIT_OBJECT_0 + 1 && wait_res != WAIT_ABANDONED_0 + 1) {
        log_error("WaitForMultipleObjects (singleton)", GetLastError());
        goto cleanup;
    }
    owns_mutex = 1;

    wchar_t dest_path[PATH_CAP];
    if (!resolve_bridge_path(dest_path)) {
        log_msg("et_bridge: BSB_ET_BRIDGE_PATH not set (start via launch-beyond.sh)\n");
        goto cleanup;
    }
    uint64_t generation = GetTickCount64() ^ ((uint64_t)GetCurrentProcessId() << 32);
    if (!publish_bridge(dest_path, generation, &hFile))
        goto cleanup;
    mapping = CreateFileMappingW(hFile, NULL, PAGE_READWRITE, 0, sizeof(*dst), NULL);
    if (!mapping) {
        log_error("CreateFileMappingW (published bridge)", GetLastError());
        goto cleanup;
    }
    dst = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*dst));
    if (!dst) {
        log_error("MapViewOfFile (published bridge)", GetLastError());
        goto cleanup;
    }
    exit_code = relay(stop, dst);

cleanup:
    if (dst)
        UnmapViewOfFile(dst);
    if (mapping)
        CloseHandle(mapping);
    if (hFile != INVALID_HANDLE_VALUE)
        CloseHandle(hFile);
    if (owns_mutex)
        ReleaseMutex(mutex);
    if (mutex)
        CloseHandle(mutex);
    if (stop)
        CloseHandle(stop);
    return exit_code;
}
