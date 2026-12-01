/* SPDX-License-Identifier: Apache-2.0 */
/*
 * Native protocol, state-machine, file-safety, and wide Win32 quoting tests.
 * Note: GCC ThreadSanitizer does not model atomic_thread_fence, so test-tsan
 * checks concurrent data-race discipline rather than formal fence proofs.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "et_bridge_logic.h"
#include "et_bridge_protocol.h"
#include "et_driver_logic.h"
#include "win_cmdline.h"

#include <atomic>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <new>
#include <thread>
#include <unistd.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        std::abort(); \
    } \
} while (0)

static BsbGazeWire make_gaze(float x, float y, float z, int32_t valid)
{
    BsbGazeWire g = {x, y, z, valid};
    return g;
}

static const char *test_tmpdir()
{
    const char *tmpdir = getenv("TMPDIR");
    if (!tmpdir || tmpdir[0] != '/')
        return "/tmp";
    return tmpdir;
}

struct TempBridge {
    int fd;
    BsbBridgeFile *map;

    explicit TempBridge(uint64_t gen) : fd(-1), map(nullptr)
    {
        char path[256];
        int n = snprintf(path, sizeof(path), "%s/bsb-test-bridge.XXXXXX", test_tmpdir());
        CHECK(n > 0 && (size_t)n < sizeof(path));
        fd = mkstemp(path);
        CHECK(fd >= 0);
        CHECK(unlink(path) == 0);
        CHECK(ftruncate(fd, (off_t)sizeof(BsbBridgeFile)) == 0);
        void *p = mmap(nullptr, sizeof(BsbBridgeFile), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        CHECK(p != MAP_FAILED);
        map = new (p) BsbBridgeFile;
        bsb_bridge_init_buffer(map, gen);
    }

    ~TempBridge()
    {
        if (map && map != MAP_FAILED)
            munmap(map, sizeof(BsbBridgeFile));
        if (fd >= 0)
            close(fd);
    }

    TempBridge(const TempBridge &) = delete;
    TempBridge &operator=(const TempBridge &) = delete;
};

static void test_roundtrip_and_header_validation()
{
    TempBridge b(0x1122334455667788ULL);

    BsbGazeWire in = make_gaze(0.25f, -0.50f, -0.80f, 1);
    bsb_bridge_write(b.map, &in);

    BsbGazeWire out = {};
    uint32_t seq = 0;
    uint64_t gen = 0;
    CHECK(bsb_bridge_read_fd(b.fd, &out, &seq, &gen) == 1);
    CHECK(seq == 2u);
    CHECK(gen == 0x1122334455667788ULL);
    CHECK(out.valid == 1);
    CHECK(fabsf(out.gaze_x - 0.25f) < 1e-6f);
    CHECK(fabsf(out.gaze_y + 0.50f) < 1e-6f);
    CHECK(fabsf(out.gaze_z + 0.80f) < 1e-6f);

    /* Reject bad magic, bad version, zero generation, and stuck odd sequence. */
    BsbBridgeFile saved = *b.map;
    b.map->magic = 0xDEADBEEFu;
    CHECK(bsb_bridge_read_fd(b.fd, &out, &seq, &gen) == 0);

    *b.map = saved;
    b.map->proto_version = BSB_ET_PROTO_VERSION + 1u;
    CHECK(bsb_bridge_read_fd(b.fd, &out, &seq, &gen) == 0);

    *b.map = saved;
    b.map->generation_lo = 0;
    b.map->generation_hi = 0;
    CHECK(bsb_bridge_read_fd(b.fd, &out, &seq, &gen) == 0);

    *b.map = saved;
    b.map->seq = 3u;
    CHECK(bsb_bridge_read_fd(b.fd, &out, &seq, &gen) == 0);
}

static void test_sequence_wraparound()
{
    TempBridge b(7);
    b.map->seq = 0xFFFFFFFEu;

    BsbGazeWire in = make_gaze(0.0f, 0.0f, -1.0f, 1);
    bsb_bridge_write(b.map, &in);
    CHECK(b.map->seq == 0u);

    BsbGazeWire out = {};
    uint32_t seq = 1u;
    CHECK(bsb_bridge_read_fd(b.fd, &out, &seq, nullptr) == 1);
    CHECK(seq == 0u);

    bsb_bridge_write(b.map, &in);
    CHECK(b.map->seq == 2u);
}

static void test_concurrent_seqlock_stress()
{
    TempBridge b(42);
    std::atomic<bool> start(false);
    std::atomic<bool> stop(false);
    std::atomic<int> live_distinct(0);

    std::thread writer([&]() {
        while (!start.load(std::memory_order_acquire)) {
        }
        for (int i = 1;
             i <= 50000 || (live_distinct.load(std::memory_order_acquire) < 20 && i <= 20000000);
             i++) {
            float v = (float)(i & 1023);
            BsbGazeWire g = make_gaze(v, v + 1.0f, -(v + 2.0f), 1);
            bsb_bridge_write(b.map, &g);
            if (i > 50000)
                std::this_thread::yield();
        }
        stop.store(true, std::memory_order_release);
    });

    std::thread reader([&]() {
        uint32_t last_seq = 0;
        int post_stop = 0;
        start.store(true, std::memory_order_release);
        for (;;) {
            BsbGazeWire out = {};
            uint32_t seq = 0;
            bool done = stop.load(std::memory_order_acquire);
            if (bsb_bridge_read_fd(b.fd, &out, &seq, nullptr) && seq != 0) {
                /* Verify payload matches the observed commit and has no torn fields. */
                CHECK(out.valid == 1);
                CHECK(fabsf(out.gaze_x - (float)((seq / 2u) & 1023u)) < 1e-5f);
                CHECK(fabsf(out.gaze_y - (out.gaze_x + 1.0f)) < 1e-5f);
                CHECK(fabsf(out.gaze_z + (out.gaze_x + 2.0f)) < 1e-5f);
                if (seq != last_seq) {
                    last_seq = seq;
                    live_distinct.fetch_add(1, std::memory_order_relaxed);
                }
            }
            if (done && ++post_stop >= 64)
                break;
        }
    });

    writer.join();
    reader.join();
    CHECK(live_distinct.load() >= 20);
}

static void test_driver_lifecycle_and_staleness()
{
    TempBridge b(100);
    BsbGazeWire stale = make_gaze(0.3f, 0.4f, -0.5f, 1);
    bsb_bridge_write(b.map, &stale);

    BsbDriverState st = {};
    BsbDriverGazeOut out = {};
    bool submit = false, reopen = false;

    /* First read captures baseline; must NOT flash pre-existing stale gaze. */
    bsb_driver_step_fd(&st, b.fd, 1000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    /* Simulate OpenVR update failure: do not call ack_submit, verify retry. */
    bsb_driver_step_fd(&st, b.fd, 2000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid);
    bsb_driver_ack_submit(&st, false);

    /* Subsequent unchanged read suppresses duplicate invalid submit. */
    bsb_driver_step_fd(&st, b.fd, 3000LL, &out, &submit, &reopen);
    CHECK(!submit && !reopen);

    /* Fresh commit produces normalized gaze. */
    BsbGazeWire live = make_gaze(3.0f, 4.0f, 0.0f, 1);
    bsb_bridge_write(b.map, &live);
    bsb_driver_step_fd(&st, b.fd, 10000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);
    CHECK(fabsf(out.target_x - 0.6f) < 1e-5f);
    CHECK(fabsf(out.target_y - 0.8f) < 1e-5f);
    bsb_driver_ack_submit(&st, true);

    /* Non-finite, zero, or malformed-valid payloads invalidate cleanly. */
    const BsbGazeWire invalid_cases[] = {
        make_gaze(NAN, 0.0f, -1.0f, 1),
        make_gaze(0.0f, 0.0f, 0.0f, 1),
        make_gaze(INFINITY, 0.0f, -1.0f, 1),
        make_gaze(0.0f, -INFINITY, -1.0f, 1),
        make_gaze(0.0f, 0.0f, -1.0f, 2),
    };
    int64_t t_bad = 15000000LL;
    for (size_t i = 0; i < sizeof(invalid_cases) / sizeof(invalid_cases[0]); i++) {
        bsb_bridge_write(b.map, &live);
        bsb_driver_step_fd(&st, b.fd, t_bad, &out, &submit, &reopen);
        CHECK(submit && out.valid);
        bsb_driver_ack_submit(&st, true);
        t_bad += 1000000LL;
        bsb_bridge_write(b.map, &invalid_cases[i]);
        bsb_driver_step_fd(&st, b.fd, t_bad, &out, &submit, &reopen);
        CHECK(submit && !out.valid);
        bsb_driver_ack_submit(&st, false);
        t_bad += 1000000LL;
    }

    /* Valid again, then freeze past 500 ms (invalidate) and 1000 ms (reopen). */
    bsb_bridge_write(b.map, &live);
    bsb_driver_step_fd(&st, b.fd, 30000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid);
    bsb_driver_ack_submit(&st, true);

    bsb_driver_step_fd(&st, b.fd, 30000000LL + BSB_STALE_INVALIDATE_NS, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    bsb_driver_ack_submit(&st, false);

    bsb_driver_step_fd(&st, b.fd, 30000000LL + BSB_STALE_REOPEN_NS, &out, &submit, &reopen);
    CHECK(!submit && reopen);

    /* Long RunFrame pause / suspend must not serve an unseen stale commit as fresh. */
    bsb_driver_reset_bridge(&st);
    bsb_driver_step_fd(&st, b.fd, 40000000LL, &out, &submit, &reopen);
    bsb_bridge_write(b.map, &live);
    bsb_driver_step_fd(&st, b.fd, 41000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid);
    bsb_driver_ack_submit(&st, true);
    bsb_bridge_write(b.map, &live);
    bsb_driver_step_fd(&st, b.fd, 41000000LL + 3000000000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    bsb_driver_ack_submit(&st, false);
    bsb_bridge_write(b.map, &live);
    bsb_driver_step_fd(&st, b.fd, 41000000LL + 3010000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);
    bsb_driver_ack_submit(&st, true);

    /* Step-to-step clock regression between updates invalidates immediately. */
    bsb_driver_step_fd(&st, b.fd, 41000000LL + 3060000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid);
    bsb_driver_ack_submit(&st, true);
    bsb_driver_step_fd(&st, b.fd, 41000000LL + 3030000000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    bsb_driver_ack_submit(&st, false);

    /* Clock regression fails safe and does not resurrect stale gaze on catch-up. */
    bsb_driver_reset_bridge(&st);
    bsb_driver_step_fd(&st, b.fd, 50000000LL, &out, &submit, &reopen);
    bsb_bridge_write(b.map, &live);
    bsb_driver_step_fd(&st, b.fd, 60000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid);
    bsb_driver_ack_submit(&st, true);
    bsb_driver_step_fd(&st, b.fd, 55000000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid);
    bsb_driver_ack_submit(&st, false);
    bsb_driver_step_fd(&st, b.fd, 65000000LL, &out, &submit, &reopen);
    CHECK(!submit && !out.valid);

    /* Extreme signed timestamp difference saturates without UB. */
    bool regressed = true;
    CHECK(bsb_elapsed_ns(INT64_MAX, -1, &regressed) == INT64_MAX && !regressed);

    /* Generation change triggers fresh sample even if seq stayed equal. */
    bsb_driver_ack_submit(&st, false);
    bsb_driver_reset_bridge(&st);
    bsb_driver_step_fd(&st, b.fd, 100000000LL, &out, &submit, &reopen);
    b.map->generation_lo ^= 1u;
    bsb_driver_step_fd(&st, b.fd, 110000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid);

    /* Missing bridge while last acked sample was valid must emit one invalidation. */
    bsb_driver_ack_submit(&st, true);
    bsb_driver_step_fd(&st, -1, 120000000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    bsb_driver_ack_submit(&st, false);
    bsb_driver_step_fd(&st, -1, 130000000LL, &out, &submit, &reopen);
    CHECK(!submit && !reopen);

    /* Failed read on first frame after >= 500 ms gap must not let the next frame accept stale seq. */
    bsb_driver_reset_bridge(&st);
    bsb_driver_step_snapshot(&st, true, true, &live, 1u, 77u, 0LL, &out, &submit, &reopen);
    bsb_driver_ack_submit(&st, false);
    bsb_driver_step_snapshot(&st, true, true, &live, 2u, 77u, 5000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);
    bsb_driver_ack_submit(&st, true);
    /* 625 ms gap with read failure (e.g. EIO or torn read): invalidates, retains needs_rebaseline. */
    bsb_driver_step_snapshot(&st, true, false, &live, 0u, 0u, 630000000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    bsb_driver_ack_submit(&st, false);
    /* Next frame reads unseen seq=4 written before pause: must re-baseline instead of submitting valid. */
    bsb_driver_step_snapshot(&st, true, true, &live, 4u, 77u, 637000000LL, &out, &submit, &reopen);
    CHECK(!submit && !out.valid && !reopen);
    bsb_driver_step_snapshot(&st, true, true, &live, 4u, 77u, 644000000LL, &out, &submit, &reopen);
    CHECK(!submit && !out.valid && !reopen);
    /* Subsequent genuine advance to seq=6 restores valid gaze. */
    bsb_driver_step_snapshot(&st, true, true, &live, 6u, 77u, 651000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);

    /* Sustained read outage >= 500 ms with 10 ms frames must re-baseline on recovery. */
    bsb_driver_reset_bridge(&st);
    bsb_driver_ack_submit(&st, false);
    bsb_driver_step_snapshot(&st, true, true, &live, 2u, 88u, 0LL, &out, &submit, &reopen);
    bsb_driver_ack_submit(&st, false);
    bsb_driver_step_snapshot(&st, true, true, &live, 4u, 88u, 5000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);
    bsb_driver_ack_submit(&st, true);
    for (int64_t t = 15; t <= 595; t += 10) {
        bsb_driver_step_snapshot(&st, true, false, &live, 0u, 0u, t * 1000000LL, &out, &submit, &reopen);
        if (submit)
            bsb_driver_ack_submit(&st, out.valid);
    }
    CHECK(!st.ack_valid);
    /* Recovery at 605 ms sees unseen seq=6 (599 ms old): must re-baseline, not submit valid. */
    bsb_driver_step_snapshot(&st, true, true, &live, 6u, 88u, 605000000LL, &out, &submit, &reopen);
    CHECK(!submit && !out.valid && !reopen);
    /* Next genuine advance at 615 ms restores valid gaze. */
    bsb_driver_step_snapshot(&st, true, true, &live, 8u, 88u, 615000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);

    /* Failed invalid-gaze submit must be retried immediately on subsequent read failures. */
    bsb_driver_reset_bridge(&st);
    bsb_driver_ack_submit(&st, false);
    bsb_driver_step_snapshot(&st, true, true, &live, 2u, 99u, 0LL, &out, &submit, &reopen);
    bsb_driver_ack_submit(&st, false);
    bsb_driver_step_snapshot(&st, true, true, &live, 4u, 99u, 10000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);
    bsb_driver_ack_submit(&st, true);
    BsbGazeWire inv_payload = {0.0f, 0.0f, -1.0f, 0u};
    bsb_driver_step_snapshot(&st, true, true, &inv_payload, 6u, 99u, 20000000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    /* Do NOT acknowledge invalid submit (simulate transient OpenVR submit error). */
    bsb_driver_step_snapshot(&st, true, false, &live, 0u, 0u, 30000000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
    bsb_driver_ack_submit(&st, false);
    /* Once acknowledged, read failures under 500 ms do not spam redundant invalid submits. */
    bsb_driver_step_snapshot(&st, true, false, &live, 0u, 0u, 40000000LL, &out, &submit, &reopen);
    CHECK(!submit && !out.valid && !reopen);
    /* New valid sequence resumes valid gaze immediately. */
    bsb_driver_step_snapshot(&st, true, true, &live, 8u, 99u, 50000000LL, &out, &submit, &reopen);
    CHECK(submit && out.valid && !reopen);
}

static void test_relay_state_machine_and_header()
{
    CHECK(bsb_bridge_header_matches(sizeof(BsbBridgeFile), BSB_ET_MAGIC, BSB_ET_PROTO_VERSION));
    CHECK(!bsb_bridge_header_matches(sizeof(BsbBridgeFile) - 1, BSB_ET_MAGIC, BSB_ET_PROTO_VERSION));
    CHECK(!bsb_bridge_header_matches(88, BSB_ET_MAGIC, 1u));
    CHECK(!bsb_bridge_header_matches(sizeof(BsbBridgeFile), 0x12345678u, BSB_ET_PROTO_VERSION));
    CHECK(!bsb_bridge_header_matches(sizeof(BsbBridgeFile), BSB_ET_MAGIC, BSB_ET_PROTO_VERSION + 1u));

    BsbRelayState st = {};
    bsb_relay_reset_source(&st, 1000u);
    BsbGazeWire wire = {};
    int write = 0, reopen = 0;

    /* Initial timestamp is suppressed so stale shared memory never flashes. */
    bsb_relay_step(&st, 1, 500, 1, 0.1f, 0.2f, -0.9f, 1005u, &wire, &write, &reopen);
    CHECK(!write && !reopen);
    bsb_relay_step(&st, 1, 500, 1, 0.1f, 0.2f, -0.9f, 1100u, &wire, &write, &reopen);
    CHECK(!write && !reopen);

    /* Advancing timestamp with strict is_valid == 1 writes gaze. */
    bsb_relay_step(&st, 1, 501, 1, 0.2f, -0.1f, -0.97f, 1110u, &wire, &write, &reopen);
    CHECK(write && !reopen && wire.valid == 1 && wire.gaze_x == 0.2f && wire.gaze_z == -0.97f);

    /* Unchanged timestamp produces zero writes. */
    bsb_relay_step(&st, 1, 501, 1, 0.2f, -0.1f, -0.97f, 1200u, &wire, &write, &reopen);
    CHECK(!write && !reopen);

    /* Non-1 is_valid (-1 or 0) publishes invalid gaze. */
    bsb_relay_step(&st, 1, 502, -1, 0.3f, 0.0f, -0.95f, 1210u, &wire, &write, &reopen);
    CHECK(write && !reopen && wire.valid == 0);
    bsb_relay_step(&st, 1, 503, 1, 0.1f, 0.0f, -0.99f, 1220u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1);

    /* Zero timestamp invalidates immediately and clears has_live_ts. */
    bsb_relay_step(&st, 1, 0, 1, 0.1f, 0.0f, -0.99f, 1225u, &wire, &write, &reopen);
    CHECK(write && !reopen && wire.valid == 0);
    bsb_relay_step(&st, 1, 0, 1, 0.1f, 0.0f, -0.99f, 1230u, &wire, &write, &reopen);
    CHECK(!write && !reopen);
    bsb_relay_step(&st, 1, 500, 1, 0.1f, 0.0f, -0.99f, 1235u, &wire, &write, &reopen);
    CHECK(!write && !reopen); /* returning to initial_ts is not live */

    /* Fresh advancing timestamp resumes live stream; 500 ms stall invalidates once; 2000 ms reopens. */
    bsb_relay_step(&st, 1, 504, 1, 0.0f, 0.1f, -0.99f, 1240u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1);
    bsb_relay_step(&st, 1, 504, 1, 0.0f, 0.1f, -0.99f, 1740u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 0 && !reopen);
    bsb_relay_step(&st, 1, 504, 1, 0.0f, 0.1f, -0.99f, 1900u, &wire, &write, &reopen);
    CHECK(!write && !reopen);
    bsb_relay_step(&st, 1, 504, 1, 0.0f, 0.1f, -0.99f, 3240u, &wire, &write, &reopen);
    CHECK(!write && reopen);

    /* Reset keeps published_valid intact while clearing source baseline. */
    st.published_valid = 1;
    bsb_relay_reset_source(&st, 4000u);
    CHECK(st.published_valid == 1 && !st.has_initial_ts && !st.has_live_ts);

    /* Poll gap >= stale threshold must re-baseline instead of publishing an unseen old timestamp. */
    st = {};
    bsb_relay_reset_source(&st, 0u);
    bsb_relay_step(&st, 1, 1, 1, 0.0f, 0.0f, -1.0f, 0u, &wire, &write, &reopen);
    CHECK(!write && !reopen);
    bsb_relay_step(&st, 1, 2, 1, 0.1f, 0.2f, -0.97f, 10u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1 && !reopen);
    /* Producer updated to ts=3 while relay paused for 600 ms: invalidate and suppress ts=3. */
    bsb_relay_step(&st, 1, 3, 1, 0.3f, 0.0f, -0.95f, 610u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 0 && !reopen);
    bsb_relay_step(&st, 1, 3, 1, 0.3f, 0.0f, -0.95f, 615u, &wire, &write, &reopen);
    CHECK(!write && !reopen);
    /* Another live timestamp advance after re-baseline resumes valid gaze. */
    bsb_relay_step(&st, 1, 4, 1, 0.2f, 0.1f, -0.97f, 620u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1 && !reopen);
    /* Long 2200 ms poll gap invalidates, suppresses unseen ts=5, and requests reopen. */
    bsb_relay_step(&st, 1, 5, 1, 0.4f, 0.0f, -0.91f, 2820u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 0 && reopen);
    /* Torn read (sample_ok=0) on post-gap poll clears baseline so next valid read is suppressed. */
    bsb_relay_reset_source(&st, 3000u);
    bsb_relay_step(&st, 1, 10, 1, 0.0f, 0.0f, -1.0f, 3000u, &wire, &write, &reopen);
    bsb_relay_step(&st, 1, 11, 1, 0.1f, 0.0f, -0.99f, 3010u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1);
    bsb_relay_step(&st, 0, 0, 0, 0.0f, 0.0f, 0.0f, 3610u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 0 && !reopen);
    bsb_relay_step(&st, 1, 12, 1, 0.2f, 0.0f, -0.98f, 3615u, &wire, &write, &reopen);
    CHECK(!write && !reopen);
    bsb_relay_step(&st, 1, 13, 1, 0.2f, 0.0f, -0.98f, 3620u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1 && !reopen);

    /* Sustained sample_ok=0 read outage >= 500 ms with 10 ms polls must re-baseline on recovery. */
    bsb_relay_reset_source(&st, 5000u);
    st.published_valid = 0;
    bsb_relay_step(&st, 1, 20, 1, 0.0f, 0.0f, -1.0f, 5000u, &wire, &write, &reopen);
    bsb_relay_step(&st, 1, 21, 1, 0.1f, 0.0f, -0.99f, 5010u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1);
    int saw_invalid = 0;
    for (uint64_t t = 5020u; t <= 5600u; t += 10u) {
        bsb_relay_step(&st, 0, 0, 0, 0.0f, 0.0f, 0.0f, t, &wire, &write, &reopen);
        if (write && wire.valid == 0)
            saw_invalid = 1;
    }
    CHECK(saw_invalid && !st.published_valid);
    /* Recovery at 5610 ms sees unseen ts=22: must suppress as new baseline, then ts=23 publishes. */
    bsb_relay_step(&st, 1, 22, 1, 0.2f, 0.0f, -0.98f, 5610u, &wire, &write, &reopen);
    CHECK(!write && !reopen);
    bsb_relay_step(&st, 1, 23, 1, 0.2f, 0.0f, -0.98f, 5620u, &wire, &write, &reopen);
    CHECK(write && wire.valid == 1 && !reopen);
}

static void test_failed_initial_read_eventually_reopens()
{
    TempBridge stuck(5);
    stuck.map->seq = 1u; /* stuck odd */

    BsbDriverState st = {};
    BsbDriverGazeOut out = {};
    bool submit = false, reopen = false;
    bsb_driver_step_fd(&st, stuck.fd, 1000LL, &out, &submit, &reopen);
    CHECK(!reopen);
    bsb_driver_step_fd(&st, stuck.fd, 1000LL + BSB_STALE_REOPEN_NS, &out, &submit, &reopen);
    CHECK(reopen && submit && !out.valid);

    /* Unreadable replacement while valid gaze is acked must invalidate immediately. */
    st = {};
    bsb_driver_ack_submit(&st, true);
    bsb_driver_reset_bridge(&st);
    bsb_driver_step_fd(&st, stuck.fd, 2000LL, &out, &submit, &reopen);
    CHECK(submit && !out.valid && !reopen);
}

static void test_linux_file_safety_and_rename()
{
    char dir[256];
    int dlen = snprintf(dir, sizeof(dir), "%s/bsb-proto-test.XXXXXX", test_tmpdir());
    CHECK(dlen > 0 && (size_t)dlen < sizeof(dir));
    CHECK(mkdtemp(dir) != nullptr);

    char missing[320], reg[320], sym[320], fifo[320], tmp[320];
    snprintf(missing, sizeof(missing), "%s/missing", dir);
    snprintf(reg, sizeof(reg), "%s/gaze.bin", dir);
    snprintf(sym, sizeof(sym), "%s/link.bin", dir);
    snprintf(fifo, sizeof(fifo), "%s/pipe.bin", dir);
    snprintf(tmp, sizeof(tmp), "%s/gaze.tmp", dir);

    int bfd1 = -1, bfd2 = -1;
    dev_t dev = 0;
    ino_t ino1 = 0, ino2 = 0;

    CHECK(bsb_open_bridge_file(missing, &bfd1, &dev, &ino1) == -ENOENT);

    /* Real FIFO must fail immediately without blocking. */
    CHECK(mkfifo(fifo, 0600) == 0);
    CHECK(bsb_open_bridge_file(fifo, &bfd1, &dev, &ino1) == -EINVAL);

    /* Directory rejected. */
    CHECK(bsb_open_bridge_file(dir, &bfd1, &dev, &ino1) == -EINVAL);

    /* Wrong-size regular file rejected. */
    int fd = open(reg, O_CREAT | O_RDWR | O_TRUNC, 0600);
    CHECK(fd >= 0);
    CHECK(write(fd, "short", 5) == 5);
    close(fd);
    CHECK(bsb_open_bridge_file(reg, &bfd1, &dev, &ino1) == -EINVAL);

    /* Valid size but world-writable rejected. */
    BsbBridgeFile init;
    bsb_bridge_init_buffer(&init, 10);
    fd = open(reg, O_CREAT | O_RDWR | O_TRUNC, 0600);
    CHECK(fd >= 0);
    CHECK(write(fd, &init, sizeof(init)) == (ssize_t)sizeof(init));
    CHECK(fchmod(fd, 0666) == 0);
    close(fd);
    CHECK(bsb_open_bridge_file(reg, &bfd1, &dev, &ino1) == -EINVAL);

    /* User-private-group mode 0664 (umask 002) is accepted when owned by euid. */
    CHECK(chmod(reg, 0664) == 0);
    CHECK(symlink(reg, sym) == 0);
    CHECK(bsb_open_bridge_file(sym, &bfd1, &dev, &ino1) == -ELOOP);

    /* Valid 0664 regular file opens and keeps inode after atomic rename. */
    CHECK(bsb_open_bridge_file(reg, &bfd1, &dev, &ino1) == 0);
    CHECK(bfd1 >= 0);
    BsbGazeWire wire = {};
    uint32_t seq = 0;
    uint64_t gen1 = 0, gen2 = 0;
    CHECK(bsb_bridge_read_fd(bfd1, &wire, &seq, &gen1) == 1);
    CHECK(gen1 == 10u);

    BsbBridgeFile init2;
    bsb_bridge_init_buffer(&init2, 20);
    fd = open(tmp, O_CREAT | O_RDWR | O_TRUNC, 0600);
    CHECK(fd >= 0);
    CHECK(write(fd, &init2, sizeof(init2)) == (ssize_t)sizeof(init2));
    close(fd);
    CHECK(rename(tmp, reg) == 0);

    CHECK(bsb_open_bridge_file(reg, &bfd2, &dev, &ino2) == 0);
    CHECK(ino2 != ino1);
    CHECK(bsb_bridge_read_fd(bfd1, &wire, &seq, &gen1) == 1 && gen1 == 10u);
    CHECK(bsb_bridge_read_fd(bfd2, &wire, &seq, &gen2) == 1 && gen2 == 20u);

    /* External in-place truncation must fail cleanly without SIGBUS. */
    int wfd = open(reg, O_WRONLY);
    CHECK(wfd >= 0);
    CHECK(ftruncate(wfd, 0) == 0);
    close(wfd);
    CHECK(bsb_bridge_read_fd(bfd2, &wire, &seq, &gen2) == 0);
    BsbDriverState dst = {};
    bsb_driver_ack_submit(&dst, true);
    BsbDriverGazeOut dout = {};
    bool dsub = false, dreopen = false;
    bsb_driver_step_fd(&dst, bfd2, 1000LL, &dout, &dsub, &dreopen);
    CHECK(dsub && !dout.valid && !dreopen);
    bsb_driver_ack_submit(&dst, false);
    bsb_driver_step_fd(&dst, bfd2, 1000LL + BSB_STALE_REOPEN_NS, &dout, &dsub, &dreopen);
    CHECK(!dsub && dreopen);

    close(bfd1);
    close(bfd2);
    unlink(sym);
    unlink(fifo);
    unlink(reg);
    rmdir(dir);
}

static void test_wide_win_cmdline_quoting()
{
    struct Case {
        const wchar_t *arg;
        const wchar_t *expected;
    };
    const Case cases[] = {
        {L"-steamLaunch", L"-steamLaunch"},
        {L"", L"\"\""},
        {L"with space", L"\"with space\""},
        {L"tab\there", L"\"tab\there\""},
        {L"say \"hi\"", L"\"say \\\"hi\\\"\""},
        {L"C:\\Program Files\\", L"\"C:\\Program Files\\\\\""},
        {L"a\\\\\"b", L"\"a\\\\\\\\\\\"b\""},
        {L"path\\with\\caf\u00e9", L"path\\with\\caf\u00e9"},
    };

    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        wchar_t buf[128] = {};
        size_t pos = 0;
        CHECK(bsb_append_win_arg_w(buf, 128, &pos, cases[i].arg, 0) == 0);
        CHECK(wcscmp(buf, cases[i].expected) == 0);
        CHECK(pos == wcslen(cases[i].expected));
    }

    /* Overflow preserves prior prefix verbatim. */
    wchar_t small[12] = {};
    size_t pos = 0;
    CHECK(bsb_append_win_arg_w(small, 12, &pos, L"app", 0) == 0);
    CHECK(bsb_append_win_arg_w(small, 12, &pos, L"way too long arg", 1) == -1);
    CHECK(wcscmp(small, L"app") == 0);
    CHECK(pos == 3);

    /* Exact capacity fit (N-1 chars + NUL) succeeds; N chars fails. */
    wchar_t exact[6] = {};
    pos = 0;
    CHECK(bsb_append_win_arg_w(exact, 6, &pos, L"hello", 0) == 0);
    CHECK(wcscmp(exact, L"hello") == 0 && pos == 5);
    pos = 0;
    exact[0] = L'\0';
    CHECK(bsb_append_win_arg_w(exact, 6, &pos, L"hello!", 0) == -1);
    CHECK(exact[0] == L'\0' && pos == 0);
}

int main()
{
    test_roundtrip_and_header_validation();
    test_sequence_wraparound();
    test_concurrent_seqlock_stress();
    test_driver_lifecycle_and_staleness();
    test_relay_state_machine_and_header();
    test_failed_initial_read_eventually_reopens();
    test_linux_file_safety_and_rename();
    test_wide_win_cmdline_quoting();
    puts("test_et_protocol: all tests passed");
    return 0;
}
