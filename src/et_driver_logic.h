/* SPDX-License-Identifier: Apache-2.0 */
/*
 * et_driver_logic.h - Gaze state machine and safe Linux bridge reader
 *
 * Kept free of OpenVR headers so unit tests can exercise state transitions,
 * staleness timeouts, and Linux file-safety checks without SteamVR.
 */
#ifndef BSB_ET_DRIVER_LOGIC_H
#define BSB_ET_DRIVER_LOGIC_H

#include "et_bridge_protocol.h"

#include <cmath>
#include <cstdint>

#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static const int64_t BSB_STALE_INVALIDATE_NS = 500000000LL;  /* 500 ms */
static const int64_t BSB_STALE_REOPEN_NS     = 1000000000LL; /* 1000 ms */

struct BsbDriverGazeOut {
    bool  valid;
    float target_x;
    float target_y;
    float target_z;
};

struct BsbDriverState {
    bool     has_step_time;
    int64_t  last_step_ns;
    bool     has_ok_time;
    int64_t  last_ok_ns;
    bool     has_attempt_time;
    int64_t  attempt_started_ns;
    bool     has_baseline;
    bool     needs_rebaseline;
    uint32_t last_seq;
    uint64_t last_gen;
    int64_t  last_seq_change_ns;
    bool     has_fresh_sample;
    bool     ack_has_submitted;
    bool     ack_valid;
};

static inline void bsb_driver_ack_submit(BsbDriverState *st, bool submitted_valid)
{
    st->ack_has_submitted = true;
    st->ack_valid = submitted_valid;
}

static inline void bsb_driver_reset_bridge(BsbDriverState *st)
{
    BsbDriverState reset = {};
    reset.ack_has_submitted = st->ack_has_submitted;
    reset.ack_valid = st->ack_valid;
    *st = reset;
}

static inline void bsb_driver_emit_invalid(const BsbDriverState *st,
                                           BsbDriverGazeOut *out,
                                           bool *should_submit)
{
    *out = {false, 0, 0, 0};
    *should_submit = !st->ack_has_submitted || st->ack_valid;
}

static inline int64_t bsb_elapsed_ns(int64_t now_ns, int64_t ref_ns, bool *regressed)
{
    *regressed = now_ns < ref_ns;
    if (*regressed)
        return BSB_STALE_INVALIDATE_NS;
    uint64_t diff = (uint64_t)now_ns - (uint64_t)ref_ns;
    return diff > (uint64_t)INT64_MAX ? INT64_MAX : (int64_t)diff;
}

static inline int bsb_pread_exact(int fd, void *buf, size_t len, off_t off)
{
    unsigned char *dst = static_cast<unsigned char *>(buf);
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, dst + done, len - done, off + (off_t)done);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return 0;
        }
        if (n == 0)
            return 0;
        done += (size_t)n;
    }
    return 1;
}

/*
 * Read a consistent seqlock snapshot from an open bridge descriptor using
 * bounded positional reads instead of mmap, so external in-place truncation
 * returns a clean read failure instead of raising SIGBUS inside vrserver.
 */
static inline int bsb_bridge_read_fd(int fd,
                                     BsbGazeWire *out,
                                     uint32_t *out_seq,
                                     uint64_t *out_gen)
{
    if (fd < 0)
        return 0;

    for (int attempt = 0; attempt < BSB_ET_MAX_RETRIES; attempt++) {
        uint32_t s1 = 0;
        if (!bsb_pread_exact(fd, &s1, sizeof(s1), (off_t)offsetof(BsbBridgeFile, seq)))
            return 0;
        if (s1 & 1u)
            continue;

        BsbBridgeFile snap;
        if (!bsb_pread_exact(fd, &snap, sizeof(snap), 0))
            return 0;
        if (snap.seq != s1)
            continue;

        uint32_t s2 = 0;
        if (!bsb_pread_exact(fd, &s2, sizeof(s2), (off_t)offsetof(BsbBridgeFile, seq)))
            return 0;
        if (s1 == s2) {
            uint64_t gen = ((uint64_t)snap.generation_hi << 32) | snap.generation_lo;
            if (snap.magic != BSB_ET_MAGIC ||
                snap.proto_version != BSB_ET_PROTO_VERSION ||
                gen == 0)
                return 0;
            memcpy(out, snap.payload, sizeof(*out));
            if (out_seq)
                *out_seq = s1;
            if (out_gen)
                *out_gen = gen;
            return 1;
        }
    }
    return 0;
}

/*
 * Advance driver state by one frame from a pre-read snapshot.
 *
 * Requires at least one observed seqlock advance after opening/reopening the
 * bridge file before reporting valid gaze, so reopening a file left by a
 * crashed relay never flashes outdated gaze into SteamVR.
 */
static inline void bsb_driver_step_snapshot(BsbDriverState *st,
                                            bool has_bridge,
                                            bool read_ok,
                                            const BsbGazeWire *gaze,
                                            uint32_t seq,
                                            uint64_t gen,
                                            int64_t now_ns,
                                            BsbDriverGazeOut *out,
                                            bool *should_submit,
                                            bool *should_reopen)
{
    *should_submit = false;
    *should_reopen = false;

    bool step_regressed = false;
    if (st->has_step_time)
        (void)bsb_elapsed_ns(now_ns, st->last_step_ns, &step_regressed);
    st->has_step_time = true;
    st->last_step_ns = now_ns;
    if (step_regressed && st->has_baseline)
        st->needs_rebaseline = true;

    if (!has_bridge) {
        if (st->ack_valid)
            bsb_driver_emit_invalid(st, out, should_submit);
        return;
    }

    if (!st->has_attempt_time) {
        st->has_attempt_time = true;
        st->attempt_started_ns = now_ns;
    }

    bool regressed;
    if (!read_ok) {
        int64_t ref_ns = st->has_baseline ? st->last_seq_change_ns : st->attempt_started_ns;
        int64_t age_ns = bsb_elapsed_ns(now_ns, ref_ns, &regressed);
        *should_reopen = age_ns >= BSB_STALE_REOPEN_NS;
        if (regressed || step_regressed) {
            st->has_fresh_sample = false;
            st->attempt_started_ns = now_ns;
            st->last_seq_change_ns = now_ns;
            if (st->has_baseline)
                st->needs_rebaseline = true;
        }
        if ((!st->has_fresh_sample && st->ack_valid) ||
            age_ns >= BSB_STALE_INVALIDATE_NS ||
            regressed ||
            step_regressed)
            bsb_driver_emit_invalid(st, out, should_submit);
        return;
    }

    bool ok_regressed = false;
    bool obs_gap = st->needs_rebaseline;
    if (st->has_ok_time) {
        int64_t ok_gap_ns = bsb_elapsed_ns(now_ns, st->last_ok_ns, &ok_regressed);
        if (ok_regressed || ok_gap_ns >= BSB_STALE_INVALIDATE_NS)
            obs_gap = true;
    }
    st->has_ok_time = true;
    st->last_ok_ns = now_ns;
    st->needs_rebaseline = false;

    if (!st->has_baseline) {
        st->has_baseline = true;
        st->has_fresh_sample = false;
        st->last_seq = seq;
        st->last_gen = gen;
        st->last_seq_change_ns = now_ns;
        bsb_driver_emit_invalid(st, out, should_submit);
        return;
    }

    if (gen != st->last_gen || seq != st->last_seq) {
        st->last_seq = seq;
        st->last_gen = gen;
        st->last_seq_change_ns = now_ns;
        st->has_fresh_sample = !obs_gap;
    }

    int64_t age_ns = bsb_elapsed_ns(now_ns, st->last_seq_change_ns, &regressed);
    if (regressed || step_regressed || ok_regressed) {
        st->has_fresh_sample = false;
        st->last_seq_change_ns = now_ns;
        bsb_driver_emit_invalid(st, out, should_submit);
        return;
    }
    if (!st->has_fresh_sample || age_ns >= BSB_STALE_INVALIDATE_NS) {
        bsb_driver_emit_invalid(st, out, should_submit);
        *should_reopen = age_ns >= BSB_STALE_REOPEN_NS;
        return;
    }

    if (gaze->valid == 1) {
        float x = gaze->gaze_x, y = gaze->gaze_y, z = gaze->gaze_z;
        float len = sqrtf(x * x + y * y + z * z);
        if (std::isfinite(x) && std::isfinite(y) && std::isfinite(z) &&
            std::isfinite(len) && len > 1e-4f) {
            *out = {true, x / len, y / len, z / len};
            *should_submit = true;
            return;
        }
    }

    st->has_fresh_sample = false;
    bsb_driver_emit_invalid(st, out, should_submit);
}

static inline void bsb_driver_step_fd(BsbDriverState *st,
                                      int fd,
                                      int64_t now_ns,
                                      BsbDriverGazeOut *out,
                                      bool *should_submit,
                                      bool *should_reopen)
{
    BsbGazeWire gaze = {};
    uint32_t seq = 0;
    uint64_t gen = 0;
    bool read_ok = bsb_bridge_read_fd(fd, &gaze, &seq, &gen) != 0;
    bsb_driver_step_snapshot(st, fd >= 0, read_ok, &gaze, seq, gen,
                             now_ns, out, should_submit, should_reopen);
}

/*
 * Use Linux statx() (GLIBC 2.28) rather than fstat()/lstat() (GLIBC 2.33 on
 * modern glibc) so driver_BeyondEyetracking.so loads natively against stock
 * Steam Linux Runtime 3.0 (sniper, glibc 2.31) as well as newer host libcs.
 */
static inline dev_t bsb_pack_dev(uint32_t major, uint32_t minor)
{
    return ((dev_t)major << 32) | (dev_t)minor;
}

static inline int bsb_lstat_dev_ino(const char *path, dev_t *out_dev, ino_t *out_ino)
{
    struct statx stx;
    if (statx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW, STATX_INO, &stx) != 0)
        return -1;
    if ((stx.stx_mask & STATX_INO) == 0)
        return -1;
    *out_dev = bsb_pack_dev(stx.stx_dev_major, stx.stx_dev_minor);
    *out_ino = (ino_t)stx.stx_ino;
    return 0;
}

/*
 * Safely open and validate the bridge file descriptor for bounded pread().
 * Rejects symlinks, FIFOs/devices, foreign owners, world-writable files, and wrong sizes.
 * Returns 0 on success or -errno (EINVAL for validation failures).
 */
static inline int bsb_open_bridge_file(const char *path,
                                       int *out_fd,
                                       dev_t *out_dev,
                                       ino_t *out_ino)
{
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0)
        return -errno;

    struct statx stx;
    unsigned int want = STATX_TYPE | STATX_MODE | STATX_UID | STATX_SIZE | STATX_INO;
    if (statx(fd, "", AT_EMPTY_PATH, want, &stx) != 0) {
        int err = errno;
        close(fd);
        return -err;
    }
    if ((stx.stx_mask & want) != want ||
        !S_ISREG(stx.stx_mode) ||
        stx.stx_uid != geteuid() ||
        (stx.stx_mode & S_IWOTH) != 0 ||
        stx.stx_size != (uint64_t)sizeof(BsbBridgeFile)) {
        close(fd);
        return -EINVAL;
    }

    *out_fd = fd;
    if (out_dev)
        *out_dev = bsb_pack_dev(stx.stx_dev_major, stx.stx_dev_minor);
    if (out_ino)
        *out_ino = (ino_t)stx.stx_ino;
    return 0;
}

#endif /* BSB_ET_DRIVER_LOGIC_H */
