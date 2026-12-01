/* SPDX-License-Identifier: Apache-2.0 */
/*
 * et_bridge_logic.h - Pure relay state machine and destination header check
 *
 * Kept free of Win32 headers so unit tests can exercise initial-timestamp
 * suppression, zero-timestamp resets, staleness invalidation, and reopen
 * thresholds hermetically on Linux.
 */
#ifndef BSB_ET_BRIDGE_LOGIC_H
#define BSB_ET_BRIDGE_LOGIC_H

#include "et_bridge_protocol.h"

#define BSB_RELAY_STALE_INVALIDATE_MS 500u
#define BSB_RELAY_STALE_REOPEN_MS     2000u

typedef struct {
    int      has_initial_ts;
    int      has_live_ts;
    int      has_ok_ms;
    int      published_valid;
    int64_t  initial_ts;
    int64_t  last_ts;
    uint64_t last_ts_change_ms;
    uint64_t last_ok_ms;
} BsbRelayState;

static inline int bsb_bridge_header_matches(uint64_t file_size,
                                            uint32_t magic,
                                            uint32_t proto_version)
{
    return file_size == (uint64_t)sizeof(BsbBridgeFile) &&
           magic == BSB_ET_MAGIC &&
           proto_version == BSB_ET_PROTO_VERSION;
}

static inline void bsb_relay_reset_source(BsbRelayState *st, uint64_t now_ms)
{
    st->has_initial_ts = 0;
    st->has_live_ts = 0;
    st->has_ok_ms = 0;
    st->initial_ts = 0;
    st->last_ts = 0;
    st->last_ts_change_ms = now_ms;
    st->last_ok_ms = now_ms;
}

static inline void bsb_relay_step(BsbRelayState *st,
                                  int sample_ok,
                                  int64_t ts,
                                  int32_t is_valid,
                                  float combined_x,
                                  float combined_y,
                                  float combined_z,
                                  uint64_t now_ms,
                                  BsbGazeWire *out_wire,
                                  int *should_write,
                                  int *should_reopen)
{
    *should_write = 0;
    *should_reopen = 0;
    memset(out_wire, 0, sizeof(*out_wire));

    int obs_gap = 0;
    if (sample_ok) {
        if (st->has_ok_ms &&
            now_ms >= st->last_ok_ms &&
            (now_ms - st->last_ok_ms) >= BSB_RELAY_STALE_INVALIDATE_MS)
            obs_gap = 1;
        st->last_ok_ms = now_ms;
        st->has_ok_ms = 1;
    }

    int ts_advanced = 0;
    if (sample_ok) {
        /*
         * On the first read or after an observation gap >= stale threshold
         * (whether from a pause or sustained read failures), any changed
         * timestamp may be old. Re-baseline without advancing last_ts_change_ms
         * and require another change before publishing valid gaze.
         */
        if (!st->has_initial_ts || obs_gap) {
            st->initial_ts = ts;
            st->last_ts = ts;
            st->has_initial_ts = 1;
            if (obs_gap)
                st->has_live_ts = 0;
        } else if (ts != st->last_ts) {
            st->last_ts = ts;
            st->last_ts_change_ms = now_ms;
            ts_advanced = 1;
            if (ts != 0 && ts != st->initial_ts)
                st->has_live_ts = 1;
        }
    }

    if (ts_advanced && st->has_live_ts && ts != 0) {
        if (is_valid == 1) {
            out_wire->gaze_x = combined_x;
            out_wire->gaze_y = combined_y;
            out_wire->gaze_z = combined_z;
            out_wire->valid = 1;
        }
        st->published_valid = out_wire->valid;
        *should_write = 1;
        return;
    }

    if (ts_advanced && ts == 0) {
        st->has_live_ts = 0;
        if (st->published_valid) {
            st->published_valid = 0;
            *should_write = 1;
        }
        return;
    }

    uint64_t stalled_ms = now_ms >= st->last_ts_change_ms
                              ? now_ms - st->last_ts_change_ms
                              : 0u;
    if (stalled_ms >= BSB_RELAY_STALE_INVALIDATE_MS && st->published_valid) {
        st->published_valid = 0;
        *should_write = 1;
    }
    if (stalled_ms >= BSB_RELAY_STALE_REOPEN_MS)
        *should_reopen = 1;
}

#endif /* BSB_ET_BRIDGE_LOGIC_H */
