/* SPDX-License-Identifier: Apache-2.0 */
/* Native SteamVR driver for the Wine-to-Linux gaze bridge. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"
#endif
#if defined(__has_include)
#if __has_include(<openvr_driver.h>)
#include <openvr_driver.h>
#elif __has_include(<openvr/openvr_driver.h>)
#include <openvr/openvr_driver.h>
#else
#error OpenVR driver header not found
#endif
#else
#include <openvr/openvr_driver.h>
#endif
#if defined(__GNUC__) || defined(__clang__)
#pragma GCC diagnostic pop
#endif

#include "et_driver_logic.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>

using namespace vr;

static bool resolve_bridge_path(char *out, size_t cap)
{
    out[0] = '\0';
    const char *override_path = getenv("BSB_ET_BRIDGE_LINUX_PATH");
    if (override_path && override_path[0] == '/') {
        int n = snprintf(out, cap, "%s", override_path);
        if (n > 0 && (size_t)n < cap)
            return true;
        out[0] = '\0';
        return false;
    }

    const char *home = getenv("HOME");
    if (home && home[0] == '/') {
        int n = snprintf(out, cap, "%s/.cache/beyond-et/gaze.bin", home);
        if (n > 0 && (size_t)n < cap)
            return true;
        out[0] = '\0';
    }
    return false;
}

static bool read_monotonic_ns(int64_t *out_ns)
{
    struct timespec ts;
#ifdef CLOCK_BOOTTIME
    if (clock_gettime(CLOCK_BOOTTIME, &ts) == 0) {
        *out_ns = (int64_t)ts.tv_sec * 1000000000LL + ts.tv_nsec;
        return true;
    }
#endif
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        *out_ns = (int64_t)ts.tv_sec * 1000000000LL + ts.tv_nsec;
        return true;
    }
    return false;
}

struct RetryTimer {
    bool started = false;
    int64_t last_ns = 0;

    bool due(int64_t now_ns, int64_t interval_ns)
    {
        bool regressed;
        if (started && bsb_elapsed_ns(now_ns, last_ns, &regressed) < interval_ns &&
            !regressed)
            return false;
        started = true;
        last_ns = now_ns;
        return true;
    }
};

class ETProvider : public IServerTrackedDeviceProvider
{
public:
    EVRInitError Init(IVRDriverContext *ctx) override
    {
        VR_INIT_SERVER_DRIVER_CONTEXT(ctx);
        if (!resolve_bridge_path(m_active_path, sizeof(m_active_path)))
            log_msg("et_driver: no absolute bridge path or HOME configured\n");
        return VRInitError_None;
    }

    void Cleanup() override
    {
        if (m_state.ack_valid) {
            BsbDriverGazeOut invalid = {};
            submit(invalid);
        }
        close_bridge();
        m_active_path[0] = '\0';
        reset_hmd_binding();
        m_open_timer = {};
        m_inode_timer = {};
        m_create_timer = {};
        m_hmd_check_timer = {};
        m_logged_open_err = false;
        m_logged_create_err = false;
        m_logged_missing_input = false;
        m_logged_upd_err = false;
        m_logged_stale = false;
        m_state = {};
        VR_CLEANUP_SERVER_DRIVER_CONTEXT();
    }

    const char *const *GetInterfaceVersions() override { return k_InterfaceVersions; }

    void RunFrame() override
    {
        BsbDriverGazeOut out = {};
        bool should_submit = false;
        int64_t now_ns = 0;
        if (!read_monotonic_ns(&now_ns)) {
            bsb_driver_emit_invalid(&m_state, &out, &should_submit);
            if (should_submit)
                submit(out);
            return;
        }

        if (m_fd < 0) {
            try_open_bridge(now_ns);
        } else if (m_inode_timer.due(now_ns, 500000000LL)) {
            dev_t cur_dev = 0;
            ino_t cur_ino = 0;
            if (bsb_lstat_dev_ino(m_active_path, &cur_dev, &cur_ino) == 0 &&
                (cur_dev != m_dev || cur_ino != m_ino))
                reopen_bridge(now_ns);
        }

        if (m_hmd_container != k_ulInvalidPropertyContainer &&
            m_hmd_check_timer.due(now_ns, 1000000000LL)) {
            if (IVRProperties *props = VRPropertiesRaw()) {
                PropertyContainerHandle_t cur =
                    props->TrackedDeviceToPropertyContainer(k_unTrackedDeviceIndex_Hmd);
                if (cur != m_hmd_container)
                    reset_hmd_binding();
            }
        }

        if (m_active_path[0] != '\0' &&
            (m_eye == k_ulInvalidInputComponentHandle || !m_xr_gaze_enabled))
            try_create_eye_component(now_ns);

        bool should_reopen = false;
        bsb_driver_step_fd(&m_state, m_fd, now_ns, &out, &should_submit, &should_reopen);
        if (should_submit && submit(out) && out.valid && m_logged_stale) {
            log_msg("et_driver: gaze stream resumed\n");
            m_logged_stale = false;
        }

        if (should_reopen) {
            if (!m_logged_stale) {
                log_msg("et_driver: bridge stale, waiting for relay\n");
                m_logged_stale = true;
            }
            reopen_bridge(now_ns);
        }
    }

    bool ShouldBlockStandbyMode() override { return false; }
    void EnterStandby() override {}
    void LeaveStandby() override {}

private:
    int m_fd = -1;
    char m_active_path[4096] = {};
    dev_t m_dev = 0;
    ino_t m_ino = 0;
    PropertyContainerHandle_t m_hmd_container = k_ulInvalidPropertyContainer;
    VRInputComponentHandle_t m_eye = k_ulInvalidInputComponentHandle;
    bool m_xr_gaze_enabled = false;
    RetryTimer m_open_timer;
    RetryTimer m_inode_timer;
    RetryTimer m_create_timer;
    RetryTimer m_hmd_check_timer;
    bool m_logged_open_err = false;
    bool m_logged_create_err = false;
    bool m_logged_missing_input = false;
    bool m_logged_prop_err = false;
    bool m_logged_upd_err = false;
    bool m_logged_stale = false;
    BsbDriverState m_state = {};

    static void log_msg(const char *msg)
    {
        if (IVRDriverLog *log = VRDriverLog())
            log->Log(msg);
        else
            fputs(msg, stderr);
    }

    static void log_error(const char *operation, int error)
    {
        char message[128];
        snprintf(message, sizeof(message), "et_driver: %s failed (error %d)\n",
                 operation, error);
        log_msg(message);
    }

    void reset_hmd_binding()
    {
        m_hmd_container = k_ulInvalidPropertyContainer;
        m_eye = k_ulInvalidInputComponentHandle;
        m_xr_gaze_enabled = false;
        m_logged_prop_err = false;
        m_state.ack_has_submitted = false;
    }

    void close_bridge()
    {
        if (m_fd >= 0)
            close(m_fd);
        m_fd = -1;
        m_dev = 0;
        m_ino = 0;
    }

    void try_open_bridge(int64_t now_ns)
    {
        if (m_active_path[0] == '\0' || !m_open_timer.due(now_ns, 250000000LL))
            return;
        int rc = bsb_open_bridge_file(m_active_path, &m_fd, &m_dev, &m_ino);
        if (rc == 0) {
            m_logged_open_err = false;
            m_inode_timer.started = true;
            m_inode_timer.last_ns = now_ns;
        } else if (rc != -ENOENT && !m_logged_open_err) {
            log_error("open bridge file", -rc);
            m_logged_open_err = true;
        }
    }

    void reopen_bridge(int64_t now_ns)
    {
        close_bridge();
        bsb_driver_reset_bridge(&m_state);
        m_open_timer = {};
        try_open_bridge(now_ns);
    }

    static unsigned char ascii_lower(char c)
    {
        unsigned char u = static_cast<unsigned char>(c);
        return (u >= 'A' && u <= 'Z') ? static_cast<unsigned char>(u + ('a' - 'A')) : u;
    }

    static bool contains_ci(const char *haystack, const char *needle)
    {
        size_t hlen = strlen(haystack);
        size_t nlen = strlen(needle);
        if (nlen == 0 || hlen < nlen)
            return false;
        for (size_t i = 0; i + nlen <= hlen; ++i) {
            size_t j = 0;
            while (j < nlen &&
                   ascii_lower(haystack[i + j]) == ascii_lower(needle[j]))
                ++j;
            if (j == nlen)
                return true;
        }
        return false;
    }

    static bool is_beyond_hmd(CVRPropertyHelpers &helpers, PropertyContainerHandle_t hmd)
    {
        char buf[256];
        ETrackedPropertyError err = TrackedProp_Success;
        helpers.GetStringProperty(hmd, vr::Prop_ManufacturerName_String, buf, sizeof(buf), &err);
        if (err == TrackedProp_Success) {
            buf[sizeof(buf) - 1] = '\0';
            if (contains_ci(buf, "bigscreen"))
                return true;
        }
        err = TrackedProp_Success;
        helpers.GetStringProperty(hmd, vr::Prop_ModelNumber_String, buf, sizeof(buf), &err);
        if (err == TrackedProp_Success) {
            buf[sizeof(buf) - 1] = '\0';
            if (contains_ci(buf, "bigscreen") || contains_ci(buf, "beyond"))
                return true;
        }
        return false;
    }

    void try_create_eye_component(int64_t now_ns)
    {
        if (!m_create_timer.due(now_ns, 1000000000LL))
            return;
        IVRProperties *props = VRPropertiesRaw();
        IVRDriverInput *input = VRDriverInput();
        if (!props)
            return;
        if (!input) {
            if (!m_logged_missing_input) {
                log_msg("et_driver: IVRDriverInput_004 unavailable (SteamVR too old?)\n");
                m_logged_missing_input = true;
            }
            return;
        }
        PropertyContainerHandle_t hmd =
            props->TrackedDeviceToPropertyContainer(k_unTrackedDeviceIndex_Hmd);
        if (hmd == k_ulInvalidPropertyContainer)
            return;

        CVRPropertyHelpers helpers(props);
        if (!is_beyond_hmd(helpers, hmd))
            return;

        if (m_hmd_container != k_ulInvalidPropertyContainer && m_hmd_container != hmd)
            reset_hmd_binding();

        if (m_eye == k_ulInvalidInputComponentHandle) {
            VRInputComponentHandle_t eye = k_ulInvalidInputComponentHandle;
            EVRInputError err = input->CreateEyeTrackingComponent(hmd, "/eyetracking", &eye);
            if (err != VRInputError_None) {
                if (!m_logged_create_err) {
                    log_error("CreateEyeTrackingComponent", (int)err);
                    m_logged_create_err = true;
                }
                return;
            }
            m_hmd_container = hmd;
            m_eye = eye;
            m_logged_create_err = false;
            m_hmd_check_timer.started = true;
            m_hmd_check_timer.last_ns = now_ns;
            log_msg("et_driver: registered /eyetracking\n");
            BsbDriverGazeOut init_invalid = {};
            submit(init_invalid);
            if (m_eye == k_ulInvalidInputComponentHandle)
                return;
        }

        if (!m_xr_gaze_enabled) {
            ETrackedPropertyError property_error = helpers.SetBoolProperty(
                hmd, vr::Prop_SupportsXrEyeGazeInteraction_Bool, true);
            if (property_error == TrackedProp_Success) {
                m_xr_gaze_enabled = true;
                m_logged_prop_err = false;
                log_msg("et_driver: enabled OpenXR eye gaze capability\n");
            } else if (!m_logged_prop_err) {
                log_error("setting OpenXR eye gaze capability", (int)property_error);
                m_logged_prop_err = true;
            }
        }
    }

    bool submit(const BsbDriverGazeOut &out)
    {
        IVRDriverInput *input = VRDriverInput();
        if (!input || m_eye == k_ulInvalidInputComponentHandle)
            return false;

        /* Unit direction from zero origin; arrival-time offset 0.0 (no vendor clock sync). */
        VREyeTrackingData_t data = {};
        data.bActive = true;
        data.bValid = out.valid;
        data.bTracked = out.valid;
        data.vGazeTarget.v[0] = out.target_x;
        data.vGazeTarget.v[1] = out.target_y;
        data.vGazeTarget.v[2] = out.target_z;
        EVRInputError err = input->UpdateEyeTrackingComponent(m_eye, &data, 0.0);
        if (err == VRInputError_None) {
            m_logged_upd_err = false;
            bsb_driver_ack_submit(&m_state, out.valid);
            return true;
        }
        if (!m_logged_upd_err) {
            log_error("UpdateEyeTrackingComponent", (int)err);
            m_logged_upd_err = true;
        }
        if (err == VRInputError_InvalidHandle || err == VRInputError_InvalidDevice)
            reset_hmd_binding();
        return false;
    }
};

static ETProvider g_provider;

extern "C" __attribute__((visibility("default")))
void *HmdDriverFactory(const char *interface_name, int *return_code)
{
    if (strcmp(IServerTrackedDeviceProvider_Version, interface_name) == 0)
        return &g_provider;

    if (return_code)
        *return_code = VRInitError_Init_InterfaceNotFound;
    return nullptr;
}
