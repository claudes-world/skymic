// SPDX-License-Identifier: MIT

#include "CMicOutputRT.h"

#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const float kSilenceDBFS = -120.0f;

typedef struct MicOutputPullSlot {
    _Atomic(void *) context;
    _Atomic(uint32_t) inFlight;
} MicOutputPullSlot;

struct MicOutputRTState {
    double sampleRate;
    int32_t channels;

    uint32_t timebaseNumer;
    uint32_t timebaseDenom;

    int16_t *drainBuffer;
    uint32_t drainCapacityFrames;

    MicOutputRTPullTrampoline pullTrampoline;

    // Writer-side mutex serializes replace_pull callers only; never touched by RT or drain threads.
    pthread_mutex_t replaceLock;
    MicOutputPullSlot slots[2];
    _Atomic(uint32_t) activeSlot;

    _Atomic(bool) renderEnabled;
    _Atomic(uint32_t) renderInFlight;

    _Atomic(bool) drainEnabled;
    _Atomic(uint64_t) drainGeneration;

    _Atomic(uint32_t) levelDBFSBits;

    _Atomic(uint64_t) callbackCount;
    _Atomic(uint64_t) drainCallbackCount;
    _Atomic(uint64_t) totalFramesRendered;
    _Atomic(uint64_t) totalFramesDrained;
    _Atomic(uint64_t) lastCallbackNs;
    _Atomic(uint64_t) lastPullNs;
    _Atomic(uint64_t) longestGapNs;
    _Atomic(uint64_t) lastGapNs;
    _Atomic(uint64_t) longestCallbackDurationNs;
    _Atomic(uint64_t) lastCallbackDurationNs;
    _Atomic(uint64_t) renderErrorCount;
    _Atomic(int32_t) lastRenderError;
};

typedef struct MicOutputRTState MicOutputRTState;

static inline uint32_t float_to_bits(float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline float bits_to_float(uint32_t bits) {
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static inline uint64_t now_ns_internal(const MicOutputRTState *state) {
    uint64_t ticks = mach_absolute_time();
    return (uint64_t)(((__uint128_t)ticks * (__uint128_t)state->timebaseNumer) /
                      (__uint128_t)state->timebaseDenom);
}

static inline void atomic_update_max_u64(_Atomic(uint64_t) *target, uint64_t value) {
    uint64_t current = atomic_load_explicit(target, memory_order_relaxed);
    while (value > current) {
        if (atomic_compare_exchange_weak_explicit(
                target, &current, value, memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

static inline float compute_dbfs_int16(const int16_t *samples, size_t sampleCount) {
    if (samples == NULL || sampleCount == 0) {
        return kSilenceDBFS;
    }
    double sumSquares = 0.0;
    for (size_t i = 0; i < sampleCount; i++) {
        double normalized = (double)samples[i] / 32768.0;
        sumSquares += normalized * normalized;
    }
    double rms = sqrt(sumSquares / (double)sampleCount);
    if (rms <= 1e-6) {
        return kSilenceDBFS;
    }
    float db = (float)(20.0 * log10(rms));
    if (db < kSilenceDBFS) {
        return kSilenceDBFS;
    }
    if (db > 0.0f) {
        return 0.0f;
    }
    return db;
}

static inline void brief_wait(uint32_t iteration) {
    if (iteration < 64) {
        sched_yield();
    } else {
        struct timespec ts;
        ts.tv_sec = 0;
        ts.tv_nsec = 50000; // 50 us
        nanosleep(&ts, NULL);
    }
}

/// Wait-free, lock-free pull invocation using the 2-slot seq_cst quiescence protocol.
static inline bool invoke_pull_lockfree(
    MicOutputRTState *state,
    int16_t *samples,
    uint32_t frameCount
) {
    for (int attempt = 0; attempt < 2; attempt++) {
        uint32_t idx = atomic_load_explicit(&state->activeSlot, memory_order_seq_cst);
        atomic_fetch_add_explicit(&state->slots[idx].inFlight, 1, memory_order_seq_cst);
        void *ctx = atomic_load_explicit(&state->slots[idx].context, memory_order_seq_cst);

        if (ctx != NULL) {
            if (state->pullTrampoline != NULL) {
                state->pullTrampoline(
                    ctx,
                    samples,
                    (int32_t)frameCount,
                    state->sampleRate,
                    state->channels
                );
            }
            atomic_fetch_sub_explicit(&state->slots[idx].inFlight, 1, memory_order_seq_cst);
            return state->pullTrampoline != NULL;
        }

        atomic_fetch_sub_explicit(&state->slots[idx].inFlight, 1, memory_order_seq_cst);

        // If activeSlot did not change while we checked, pull is genuinely NULL.
        if (atomic_load_explicit(&state->activeSlot, memory_order_seq_cst) == idx) {
            return false;
        }
    }
    return false;
}

MicOutputRTState *mic_output_rt_state_create(
    double sampleRate,
    int32_t channels,
    uint32_t drainCapacityFrames,
    MicOutputRTPullTrampoline trampoline
) {
    if (sampleRate <= 0.0 || channels <= 0 || drainCapacityFrames == 0) {
        return NULL;
    }

    MicOutputRTState *state = (MicOutputRTState *)calloc(1, sizeof(MicOutputRTState));
    if (state == NULL) {
        return NULL;
    }

    size_t drainSamples = (size_t)drainCapacityFrames * (size_t)channels;
    state->drainBuffer = (int16_t *)calloc(drainSamples, sizeof(int16_t));
    if (state->drainBuffer == NULL) {
        free(state);
        return NULL;
    }

    if (pthread_mutex_init(&state->replaceLock, NULL) != 0) {
        free(state->drainBuffer);
        free(state);
        return NULL;
    }

    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    state->timebaseNumer = info.numer;
    state->timebaseDenom = info.denom != 0 ? info.denom : 1;

    state->sampleRate = sampleRate;
    state->channels = channels;
    state->drainCapacityFrames = drainCapacityFrames;
    state->pullTrampoline = trampoline;

    for (int i = 0; i < 2; i++) {
        atomic_init(&state->slots[i].context, NULL);
        atomic_init(&state->slots[i].inFlight, 0);
    }
    atomic_init(&state->activeSlot, 0);

    atomic_init(&state->renderEnabled, false);
    atomic_init(&state->renderInFlight, 0);
    atomic_init(&state->drainEnabled, false);
    atomic_init(&state->drainGeneration, 0);

    atomic_init(&state->levelDBFSBits, float_to_bits(kSilenceDBFS));

    atomic_init(&state->callbackCount, 0);
    atomic_init(&state->drainCallbackCount, 0);
    atomic_init(&state->totalFramesRendered, 0);
    atomic_init(&state->totalFramesDrained, 0);
    atomic_init(&state->lastCallbackNs, 0);
    atomic_init(&state->lastPullNs, 0);
    atomic_init(&state->longestGapNs, 0);
    atomic_init(&state->lastGapNs, 0);
    atomic_init(&state->longestCallbackDurationNs, 0);
    atomic_init(&state->lastCallbackDurationNs, 0);
    atomic_init(&state->renderErrorCount, 0);
    atomic_init(&state->lastRenderError, noErr);

    return state;
}

void mic_output_rt_state_destroy(MicOutputRTState *state) {
    if (state == NULL) {
        return;
    }
    pthread_mutex_destroy(&state->replaceLock);
    free(state->drainBuffer);
    state->drainBuffer = NULL;
    free(state);
}

void *mic_output_rt_replace_pull(MicOutputRTState *state, void *newContext) {
    pthread_mutex_lock(&state->replaceLock);

    uint32_t oldIdx = atomic_load_explicit(&state->activeSlot, memory_order_relaxed);
    uint32_t newIdx = 1u - oldIdx;
    void *oldCtx = atomic_load_explicit(&state->slots[oldIdx].context, memory_order_relaxed);

    // 1. Publish newContext in the standby slot.
    atomic_store_explicit(&state->slots[newIdx].context, newContext, memory_order_seq_cst);
    // 2. Direct all new readers to the standby slot.
    atomic_store_explicit(&state->activeSlot, newIdx, memory_order_seq_cst);
    // 3. Clear the old slot so no late reader choosing oldIdx can observe oldCtx.
    atomic_store_explicit(&state->slots[oldIdx].context, NULL, memory_order_seq_cst);
    // 4. Wait until every reader that incremented oldIdx.inFlight before step 3 has exited.
    uint32_t spin = 0;
    while (atomic_load_explicit(&state->slots[oldIdx].inFlight, memory_order_seq_cst) != 0) {
        brief_wait(spin++);
    }
    if (newContext == NULL) {
        atomic_store_explicit(&state->lastPullNs, 0, memory_order_relaxed);
    }

    pthread_mutex_unlock(&state->replaceLock);
    return oldCtx;
}

void mic_output_rt_set_render_enabled(MicOutputRTState *state, bool enabled) {
    atomic_store_explicit(&state->renderEnabled, enabled, memory_order_seq_cst);
}

bool mic_output_rt_is_render_enabled(MicOutputRTState *state) {
    return atomic_load_explicit(&state->renderEnabled, memory_order_seq_cst);
}

void mic_output_rt_wait_render_quiescent(MicOutputRTState *state) {
    uint32_t spin = 0;
    while (atomic_load_explicit(&state->renderInFlight, memory_order_seq_cst) != 0) {
        brief_wait(spin++);
    }
}

void mic_output_rt_set_drain_enabled(MicOutputRTState *state, bool enabled) {
    atomic_store_explicit(&state->drainEnabled, enabled, memory_order_seq_cst);
}

void mic_output_rt_set_drain_generation(MicOutputRTState *state, uint64_t generation) {
    atomic_store_explicit(&state->drainGeneration, generation, memory_order_seq_cst);
}

void mic_output_rt_reset_stats(MicOutputRTState *state) {
    atomic_store_explicit(&state->levelDBFSBits, float_to_bits(kSilenceDBFS), memory_order_relaxed);
    atomic_store_explicit(&state->callbackCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->drainCallbackCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->totalFramesRendered, 0, memory_order_relaxed);
    atomic_store_explicit(&state->totalFramesDrained, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastCallbackNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastPullNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->longestGapNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastGapNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->longestCallbackDurationNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastCallbackDurationNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->renderErrorCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastRenderError, noErr, memory_order_relaxed);
}

void mic_output_rt_reset_gap_anchor(MicOutputRTState *state) {
    atomic_store_explicit(&state->lastCallbackNs, 0, memory_order_relaxed);
}

MicOutputRTMetricsSnapshot mic_output_rt_snapshot(MicOutputRTState *state) {
    MicOutputRTMetricsSnapshot snap;
    snap.callbackCount = atomic_load_explicit(&state->callbackCount, memory_order_acquire);
    snap.drainCallbackCount = atomic_load_explicit(&state->drainCallbackCount, memory_order_acquire);
    snap.totalFramesRendered = atomic_load_explicit(&state->totalFramesRendered, memory_order_relaxed);
    snap.totalFramesDrained = atomic_load_explicit(&state->totalFramesDrained, memory_order_relaxed);
    snap.longestGapNs = atomic_load_explicit(&state->longestGapNs, memory_order_relaxed);
    snap.lastGapNs = atomic_load_explicit(&state->lastGapNs, memory_order_relaxed);
    snap.longestCallbackDurationNs = atomic_load_explicit(&state->longestCallbackDurationNs, memory_order_relaxed);
    snap.lastCallbackDurationNs = atomic_load_explicit(&state->lastCallbackDurationNs, memory_order_relaxed);
    snap.renderErrorCount = atomic_load_explicit(&state->renderErrorCount, memory_order_relaxed);
    snap.lastRenderError = (OSStatus)atomic_load_explicit(&state->lastRenderError, memory_order_relaxed);
    snap.levelDBFS = bits_to_float(atomic_load_explicit(&state->levelDBFSBits, memory_order_relaxed));
    return snap;
}

uint64_t mic_output_rt_callback_count(MicOutputRTState *state) {
    return atomic_load_explicit(&state->callbackCount, memory_order_acquire);
}

float mic_output_rt_level_dbfs(MicOutputRTState *state) {
    return bits_to_float(atomic_load_explicit(&state->levelDBFSBits, memory_order_relaxed));
}

uint64_t mic_output_rt_now_ns(MicOutputRTState *state) {
    return now_ns_internal(state);
}

uint64_t mic_output_rt_last_pull_ns(MicOutputRTState *state) {
    return atomic_load_explicit(&state->lastPullNs, memory_order_relaxed);
}

bool mic_output_rt_drain_tick(MicOutputRTState *state, uint32_t frameCount) {
    if (!atomic_load_explicit(&state->drainEnabled, memory_order_seq_cst)) {
        return false;
    }
    if (frameCount == 0 || frameCount > state->drainCapacityFrames || state->drainBuffer == NULL) {
        return false;
    }

    size_t sampleCount = (size_t)frameCount * (size_t)state->channels;
    memset(state->drainBuffer, 0, sampleCount * sizeof(int16_t));

    bool pulled = invoke_pull_lockfree(state, state->drainBuffer, frameCount);
    if (pulled) {
        atomic_store_explicit(&state->lastPullNs, now_ns_internal(state), memory_order_relaxed);
        float db = compute_dbfs_int16(state->drainBuffer, sampleCount);
        atomic_store_explicit(&state->levelDBFSBits, float_to_bits(db), memory_order_relaxed);
    } else {
        atomic_store_explicit(&state->levelDBFSBits, float_to_bits(kSilenceDBFS), memory_order_relaxed);
    }

    atomic_fetch_add_explicit(&state->totalFramesDrained, (uint64_t)frameCount, memory_order_relaxed);
    atomic_fetch_add_explicit(&state->drainCallbackCount, 1, memory_order_release);
    return pulled;
}

bool mic_output_rt_drain_tick_for_generation(
    MicOutputRTState *state,
    uint32_t frameCount,
    uint64_t expectedGeneration
) {
    if (expectedGeneration == 0) {
        return false;
    }
    if (atomic_load_explicit(&state->drainGeneration, memory_order_seq_cst) != expectedGeneration) {
        return false;
    }
    return mic_output_rt_drain_tick(state, frameCount);
}

OSStatus mic_output_rt_process_buffer(
    MicOutputRTState *state,
    int16_t *samples,
    uint32_t frameCount,
    AudioUnitRenderActionFlags *ioActionFlags
) {
    atomic_fetch_add_explicit(&state->renderInFlight, 1, memory_order_seq_cst);

    size_t sampleCount = (size_t)frameCount * (size_t)state->channels;
    size_t byteCount = sampleCount * sizeof(int16_t);

    if (!atomic_load_explicit(&state->renderEnabled, memory_order_seq_cst)) {
        if (samples != NULL && byteCount > 0) {
            memset(samples, 0, byteCount);
        }
        if (ioActionFlags != NULL) {
            *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        atomic_fetch_sub_explicit(&state->renderInFlight, 1, memory_order_seq_cst);
        return noErr;
    }

    uint64_t startNs = now_ns_internal(state);

    uint64_t prevNs = atomic_load_explicit(&state->lastCallbackNs, memory_order_relaxed);
    if (prevNs != 0 && startNs >= prevNs) {
        uint64_t gapNs = startNs - prevNs;
        atomic_store_explicit(&state->lastGapNs, gapNs, memory_order_relaxed);
        atomic_update_max_u64(&state->longestGapNs, gapNs);
    }
    atomic_store_explicit(&state->lastCallbackNs, startNs, memory_order_relaxed);

    memset(samples, 0, byteCount);
    bool pulled = invoke_pull_lockfree(state, samples, frameCount);

    if (pulled) {
        atomic_store_explicit(&state->lastPullNs, startNs, memory_order_relaxed);
        float db = compute_dbfs_int16(samples, sampleCount);
        atomic_store_explicit(&state->levelDBFSBits, float_to_bits(db), memory_order_relaxed);
    } else {
        atomic_store_explicit(&state->levelDBFSBits, float_to_bits(kSilenceDBFS), memory_order_relaxed);
        if (ioActionFlags != NULL) {
            *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
    }

    uint64_t endNs = now_ns_internal(state);
    uint64_t durationNs = (endNs >= startNs) ? (endNs - startNs) : 0;
    atomic_store_explicit(&state->lastCallbackDurationNs, durationNs, memory_order_relaxed);
    atomic_update_max_u64(&state->longestCallbackDurationNs, durationNs);

    atomic_fetch_add_explicit(&state->totalFramesRendered, (uint64_t)frameCount, memory_order_relaxed);
    atomic_fetch_add_explicit(&state->callbackCount, 1, memory_order_release);

    atomic_fetch_sub_explicit(&state->renderInFlight, 1, memory_order_seq_cst);
    return noErr;
}

OSStatus mic_output_rt_render_callback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData
) {
    (void)inTimeStamp;
    (void)inBusNumber;

    MicOutputRTState *state = (MicOutputRTState *)inRefCon;
    if (state == NULL) {
        return noErr;
    }

    if (ioData == NULL || ioData->mNumberBuffers == 0 || inNumberFrames == 0) {
        atomic_fetch_add_explicit(&state->renderErrorCount, 1, memory_order_relaxed);
        atomic_store_explicit(&state->lastRenderError, kAudioUnitErr_InvalidParameter, memory_order_relaxed);
        return kAudioUnitErr_InvalidParameter;
    }

    AudioBuffer *buf = &ioData->mBuffers[0];
    uint64_t neededBytes64 = (uint64_t)inNumberFrames * (uint64_t)state->channels * (uint64_t)sizeof(int16_t);
    if (buf->mData == NULL || neededBytes64 > (uint64_t)buf->mDataByteSize) {
        atomic_fetch_add_explicit(&state->renderErrorCount, 1, memory_order_relaxed);
        atomic_store_explicit(&state->lastRenderError, kAudioUnitErr_TooManyFramesToProcess, memory_order_relaxed);
        for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
            if (ioData->mBuffers[i].mData != NULL && ioData->mBuffers[i].mDataByteSize > 0) {
                memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
            }
        }
        if (ioActionFlags != NULL) {
            *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        return kAudioUnitErr_TooManyFramesToProcess;
    }

    for (UInt32 i = 1; i < ioData->mNumberBuffers; i++) {
        if (ioData->mBuffers[i].mData != NULL && ioData->mBuffers[i].mDataByteSize > 0) {
            memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
        }
    }

    buf->mDataByteSize = (UInt32)neededBytes64;
    return mic_output_rt_process_buffer(
        state,
        (int16_t *)buf->mData,
        inNumberFrames,
        ioActionFlags
    );
}
