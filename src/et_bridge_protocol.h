/* SPDX-License-Identifier: Apache-2.0 */
/*
 * et_bridge_protocol.h - Seqlock gaze file protocol (Wine -> Linux)
 *
 * Wire layout shared between et_bridge.exe (Wine) and driver_BeyondEyetracking.so
 * (native Linux SteamVR). Carries only combined gaze direction and validity:
 * the writer updates a shared file mapping with atomic 32-bit word stores
 * bracketed by a seqlock counter, and the Linux reader takes bounded pread()
 * snapshots via bsb_bridge_read_fd(). Assumes one writer and coherent x86-64
 * page cache with little-endian words and IEEE-754 binary32 floats.
 */
#ifndef BSB_ET_BRIDGE_PROTOCOL_H
#define BSB_ET_BRIDGE_PROTOCOL_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define BSB_ET_MAGIC         0x42534245u /* "BSBE" (little-endian bytes "EBSB") */
#define BSB_ET_PROTO_VERSION 1u
#define BSB_ET_PAYLOAD_WORDS 4u
#define BSB_ET_MAX_RETRIES   32

typedef struct {
    float   gaze_x;
    float   gaze_y;
    float   gaze_z;
    int32_t valid;
} BsbGazeWire;

typedef struct {
    uint32_t magic;
    uint32_t proto_version;
    uint32_t seq;           /* odd while writing, even when stable */
    uint32_t reserved;
    uint32_t generation_lo;
    uint32_t generation_hi;
    uint32_t payload[BSB_ET_PAYLOAD_WORDS];
} BsbBridgeFile;

#ifdef __cplusplus
#include <atomic>
#define BSB_STATIC_ASSERT(cond, msg) static_assert((cond), msg)
#else
#include <stdatomic.h>
#define BSB_STATIC_ASSERT(cond, msg) _Static_assert((cond), msg)
#endif

BSB_STATIC_ASSERT(sizeof(BsbGazeWire) == 16, "BsbGazeWire must be 16 bytes");
BSB_STATIC_ASSERT(sizeof(BsbBridgeFile) == 40, "BsbBridgeFile must be 40 bytes");
BSB_STATIC_ASSERT(offsetof(BsbBridgeFile, seq) == 8, "Sequence offset mismatch");
BSB_STATIC_ASSERT(offsetof(BsbBridgeFile, payload) == 24, "Payload offset mismatch");
BSB_STATIC_ASSERT(sizeof(uint32_t) == sizeof(unsigned int) && ATOMIC_INT_LOCK_FREE == 2,
                  "Bridge words must be always lock-free");
#undef BSB_STATIC_ASSERT

/* Initialize an unpublished buffer before atomic temp-file rename. */
static inline void bsb_bridge_init_buffer(BsbBridgeFile *dst, uint64_t generation)
{
    if (generation == 0)
        generation = 1;
    memset(dst, 0, sizeof(*dst));
    dst->magic = BSB_ET_MAGIC;
    dst->proto_version = BSB_ET_PROTO_VERSION;
    dst->generation_lo = (uint32_t)generation;
    dst->generation_hi = (uint32_t)(generation >> 32);
}

static inline void bsb_bridge_write(BsbBridgeFile *dst, const BsbGazeWire *sample)
{
    uint32_t words[BSB_ET_PAYLOAD_WORDS];
    memcpy(words, sample, sizeof(words));

    uint32_t cur = __atomic_load_n(&dst->seq, __ATOMIC_RELAXED);
    uint32_t odd = (cur & ~1u) + 1u;

    __atomic_store_n(&dst->seq, odd, __ATOMIC_RELAXED);
    __atomic_thread_fence(__ATOMIC_ACQ_REL);

    for (unsigned i = 0; i < BSB_ET_PAYLOAD_WORDS; i++)
        __atomic_store_n(&dst->payload[i], words[i], __ATOMIC_RELAXED);

    __atomic_store_n(&dst->seq, odd + 1u, __ATOMIC_RELEASE);
}

#endif /* BSB_ET_BRIDGE_PROTOCOL_H */
