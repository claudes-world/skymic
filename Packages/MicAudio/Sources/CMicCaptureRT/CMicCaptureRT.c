// SPDX-License-Identifier: MIT

#include "CMicCaptureRT.h"

#include <limits.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const uint64_t kOneSecondNs = 1000000000ULL;
static const uint64_t kMinDiscontinuityGapNs = 250000000ULL; // 250 ms
static const float kSilenceDBFS = -120.0f;
static const uint64_t kSinkSlotOpenBit = (1ULL << 63);
static const uint64_t kSinkSlotCountMask = ~(1ULL << 63);

typedef struct MicRTSinkSlot {
    _Atomic(void *) context;
    _Atomic(uint64_t) state; // bit 63 = OPEN, bits 0..62 = active audio callbacks in this slot
} MicRTSinkSlot;

static mach_timebase_info_data_t g_timebase = {0, 0};

static inline void ensure_timebase(void) {
    if (g_timebase.denom == 0) {
        mach_timebase_info_data_t info;
        mach_timebase_info(&info);
        g_timebase.numer = info.numer;
        g_timebase.denom = info.denom != 0 ? info.denom : 1;
    }
}

uint64_t mic_rt_continuous_now_ns(void) {
    ensure_timebase();
    uint64_t ticks = mach_continuous_time();
    __uint128_t scaled = ((__uint128_t)ticks * (__uint128_t)g_timebase.numer) / (__uint128_t)g_timebase.denom;
    return (uint64_t)scaled;
}

struct MicRTState {
    AudioUnit audioUnit;
    MicRTRenderProc renderProc;
    int16_t *pcmBuffer;
    uint32_t bufferCapacityFrames;
    double sampleRate;
    int32_t channels;

    uint32_t timebaseNumer;
    uint32_t timebaseDenom;

    MicRTSinkTrampoline sinkTrampoline;
    MicRTSinkSlot sinkSlots[2];
    _Atomic(uint32_t) sinkActiveIndex;
    pthread_mutex_t sinkWriteMutex;

    _Atomic(bool) muted;
    _Atomic(uint32_t) levelDBFSBits;

    _Atomic(uint64_t) callbackCount;
    _Atomic(uint64_t) firstCallbackNs;
    _Atomic(uint64_t) lastCallbackNs;
    _Atomic(uint64_t) longestGapNs;
    _Atomic(uint64_t) gapsOver1sCount;
    _Atomic(uint64_t) lastGapNs;

    // Exact frame accumulation at consistent rate before converting to time.
    double completedRenderedAudioSeconds;
    uint64_t currentRateRenderedFrames;
    _Atomic(uint64_t) renderedAudioNs;
    double completedMutedAudioSeconds;
    uint64_t currentRateMutedFrames;
    _Atomic(uint64_t) mutedAudioNs;

    _Atomic(uint32_t) minFrameCount;
    _Atomic(uint32_t) maxFrameCount;
    _Atomic(uint32_t) lastFrameCount;
    _Atomic(uint64_t) totalFrames;
    _Atomic(uint32_t) bucketFrames[MIC_RT_FRAME_SIZE_SLOTS];
    _Atomic(uint32_t) bucketSampleRates[MIC_RT_FRAME_SIZE_SLOTS];
    _Atomic(uint64_t) bucketCounts[MIC_RT_FRAME_SIZE_SLOTS];
    _Atomic(uint64_t) overflowFrameSizeCount;

    _Atomic(uint64_t) exactZeroUnmutedCallbacks;
    double completedExactZeroSeconds;
    uint64_t currentRateExactZeroFrames;
    uint64_t currentZeroRunFrames;
    bool currentZeroRunFlagged;
    _Atomic(bool) zeroRunBreakRequested;
    _Atomic(uint64_t) totalExactZeroUnmutedNs;
    _Atomic(uint64_t) currentExactZeroUnmutedRunNs;
    _Atomic(uint64_t) longestExactZeroUnmutedRunNs;
    _Atomic(uint64_t) exactZeroRunsOver1sCount;

    _Atomic(uint64_t) silentOutputCallbackCount;

    _Atomic(uint64_t) renderErrorCount;
    _Atomic(int32_t) lastRenderError;
    _Atomic(uint64_t) lastRenderErrorNs;
    _Atomic(uint64_t) oversizedBufferCount;
    _Atomic(uint32_t) lastRejectedFrameCount;

    // Lock-free single-writer background interval tracking.
    // Control thread writes bgActive, bgActiveEpoch, bgEnteredNs.
    // Audio thread exclusively writes bgStatsEpoch and all bg* metric counters.
    _Atomic(bool) bgActive;
    _Atomic(uint64_t) bgActiveEpoch;
    _Atomic(uint64_t) bgEnteredNs;
    uint64_t bgObservedEpoch;
    _Atomic(uint64_t) bgStatsEpoch;

    double bgCompletedAudioSeconds;
    uint64_t bgCurrentRateFrames;
    double bgCompletedMutedSeconds;
    uint64_t bgCurrentRateMutedFrames;
    double bgAccumRate;
    double bgCompletedExactZeroSeconds;
    uint64_t bgCurrentRateExactZeroFrames;
    uint64_t bgCurrentZeroRunFrames;
    bool bgCurrentZeroRunFlagged;

    _Atomic(uint64_t) bgCallbackCount;
    _Atomic(uint64_t) bgLastCallbackNs;
    _Atomic(uint64_t) bgRenderedAudioNs;
    _Atomic(uint64_t) bgMutedAudioNs;
    _Atomic(uint64_t) bgLongestGapNs;
    _Atomic(uint64_t) bgGapsOver1sCount;
    _Atomic(uint64_t) bgTotalExactZeroUnmutedNs;
    _Atomic(uint64_t) bgLongestExactZeroUnmutedRunNs;
    _Atomic(uint64_t) bgExactZeroRunsOver1sCount;
};

typedef struct MicRTState MicRTState;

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

static inline uint64_t seconds_to_ns(double seconds) {
    if (seconds <= 0.0 || !isfinite(seconds)) {
        return 0;
    }
    return (uint64_t)llround(seconds * 1000000000.0);
}

static inline void reset_zero_runs_audio_thread(MicRTState *state) {
    state->currentZeroRunFrames = 0;
    state->currentZeroRunFlagged = false;
    atomic_store_explicit(&state->currentExactZeroUnmutedRunNs, 0, memory_order_relaxed);
    state->bgCurrentZeroRunFrames = 0;
    state->bgCurrentZeroRunFlagged = false;
}

static const uint32_t kMaxBufferCapacityFrames = UINT32_MAX / (uint32_t)sizeof(int16_t);

MicRTState *mic_rt_state_create(uint32_t bufferCapacityFrames, MicRTSinkTrampoline trampoline) {
    if (bufferCapacityFrames == 0 || bufferCapacityFrames > kMaxBufferCapacityFrames) {
        return NULL;
    }

    MicRTState *state = (MicRTState *)calloc(1, sizeof(MicRTState));
    if (state == NULL) {
        return NULL;
    }

    state->pcmBuffer = (int16_t *)calloc((size_t)bufferCapacityFrames, sizeof(int16_t));
    if (state->pcmBuffer == NULL) {
        free(state);
        return NULL;
    }

    if (pthread_mutex_init(&state->sinkWriteMutex, NULL) != 0) {
        free(state->pcmBuffer);
        free(state);
        return NULL;
    }

    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    state->timebaseNumer = info.numer;
    state->timebaseDenom = info.denom != 0 ? info.denom : 1;

    state->bufferCapacityFrames = bufferCapacityFrames;
    state->sampleRate = 48000.0;
    state->channels = 1;
    state->renderProc = AudioUnitRender;
    state->sinkTrampoline = trampoline;

    atomic_init(&state->sinkSlots[0].context, NULL);
    atomic_init(&state->sinkSlots[0].state, kSinkSlotOpenBit);
    atomic_init(&state->sinkSlots[1].context, NULL);
    atomic_init(&state->sinkSlots[1].state, 0);
    atomic_init(&state->sinkActiveIndex, 0);
    atomic_init(&state->muted, false);
    atomic_init(&state->levelDBFSBits, float_to_bits(kSilenceDBFS));
    atomic_init(&state->callbackCount, 0);
    atomic_init(&state->firstCallbackNs, 0);
    atomic_init(&state->lastCallbackNs, 0);
    atomic_init(&state->longestGapNs, 0);
    atomic_init(&state->gapsOver1sCount, 0);
    atomic_init(&state->lastGapNs, 0);
    atomic_init(&state->renderedAudioNs, 0);
    atomic_init(&state->mutedAudioNs, 0);

    atomic_init(&state->minFrameCount, UINT32_MAX);
    atomic_init(&state->maxFrameCount, 0);
    atomic_init(&state->lastFrameCount, 0);
    atomic_init(&state->totalFrames, 0);
    for (int i = 0; i < MIC_RT_FRAME_SIZE_SLOTS; i++) {
        atomic_init(&state->bucketFrames[i], 0);
        atomic_init(&state->bucketSampleRates[i], 0);
        atomic_init(&state->bucketCounts[i], 0);
    }
    atomic_init(&state->overflowFrameSizeCount, 0);

    atomic_init(&state->exactZeroUnmutedCallbacks, 0);
    atomic_init(&state->zeroRunBreakRequested, false);
    atomic_init(&state->totalExactZeroUnmutedNs, 0);
    atomic_init(&state->currentExactZeroUnmutedRunNs, 0);
    atomic_init(&state->longestExactZeroUnmutedRunNs, 0);
    atomic_init(&state->exactZeroRunsOver1sCount, 0);

    atomic_init(&state->silentOutputCallbackCount, 0);

    atomic_init(&state->renderErrorCount, 0);
    atomic_init(&state->lastRenderError, noErr);
    atomic_init(&state->lastRenderErrorNs, 0);
    atomic_init(&state->oversizedBufferCount, 0);
    atomic_init(&state->lastRejectedFrameCount, 0);

    atomic_init(&state->bgActive, false);
    atomic_init(&state->bgActiveEpoch, 0);
    atomic_init(&state->bgEnteredNs, 0);
    atomic_init(&state->bgStatsEpoch, 0);
    atomic_init(&state->bgCallbackCount, 0);
    atomic_init(&state->bgLastCallbackNs, 0);
    atomic_init(&state->bgRenderedAudioNs, 0);
    atomic_init(&state->bgMutedAudioNs, 0);
    atomic_init(&state->bgLongestGapNs, 0);
    atomic_init(&state->bgGapsOver1sCount, 0);
    atomic_init(&state->bgTotalExactZeroUnmutedNs, 0);
    atomic_init(&state->bgLongestExactZeroUnmutedRunNs, 0);
    atomic_init(&state->bgExactZeroRunsOver1sCount, 0);

    return state;
}

void mic_rt_state_destroy(MicRTState *state) {
    if (state == NULL) {
        return;
    }
    pthread_mutex_destroy(&state->sinkWriteMutex);
    free(state->pcmBuffer);
    state->pcmBuffer = NULL;
    free(state);
}

uint32_t mic_rt_buffer_capacity_frames(MicRTState *state) {
    return state->bufferCapacityFrames;
}

bool mic_rt_resize_buffer(MicRTState *state, uint32_t newCapacityFrames) {
    if (state == NULL || newCapacityFrames == 0 || newCapacityFrames > kMaxBufferCapacityFrames || state->audioUnit != NULL) {
        return false;
    }
    if (newCapacityFrames <= state->bufferCapacityFrames) {
        return true;
    }
    int16_t *newBuf = (int16_t *)calloc((size_t)newCapacityFrames, sizeof(int16_t));
    if (newBuf == NULL) {
        return false;
    }
    free(state->pcmBuffer);
    state->pcmBuffer = newBuf;
    state->bufferCapacityFrames = newCapacityFrames;
    return true;
}

bool mic_rt_set_format(MicRTState *state, double sampleRate, int32_t channels) {
    if (state == NULL || !isfinite(sampleRate) || sampleRate <= 0.0 || channels != 1) {
        return false;
    }
    double newRate = sampleRate;
    double oldRate = (state->sampleRate > 0.0) ? state->sampleRate : 48000.0;

    if (fabs(newRate - oldRate) > 0.5) {
        state->completedRenderedAudioSeconds += (double)state->currentRateRenderedFrames / oldRate;
        state->currentRateRenderedFrames = 0;
        state->completedMutedAudioSeconds += (double)state->currentRateMutedFrames / oldRate;
        state->currentRateMutedFrames = 0;
        state->completedExactZeroSeconds += (double)state->currentRateExactZeroFrames / oldRate;
        state->currentRateExactZeroFrames = 0;

        if (state->bgAccumRate > 0.0) {
            state->bgCompletedAudioSeconds += (double)state->bgCurrentRateFrames / state->bgAccumRate;
            state->bgCurrentRateFrames = 0;
            state->bgCompletedMutedSeconds += (double)state->bgCurrentRateMutedFrames / state->bgAccumRate;
            state->bgCurrentRateMutedFrames = 0;
            state->bgCompletedExactZeroSeconds += (double)state->bgCurrentRateExactZeroFrames / state->bgAccumRate;
            state->bgCurrentRateExactZeroFrames = 0;
            state->bgAccumRate = newRate;
        }
        reset_zero_runs_audio_thread(state);
    }

    state->sampleRate = newRate;
    state->channels = 1;
    return true;
}

bool mic_rt_attach_unit(MicRTState *state, AudioUnit audioUnit, double sampleRate, int32_t channels) {
    if (state == NULL || audioUnit == NULL) {
        return false;
    }
    if (!mic_rt_set_format(state, sampleRate, channels)) {
        return false;
    }
    reset_zero_runs_audio_thread(state);
    atomic_store_explicit(&state->zeroRunBreakRequested, false, memory_order_relaxed);
    state->audioUnit = audioUnit;
    return true;
}

void mic_rt_detach_unit(MicRTState *state) {
    state->audioUnit = NULL;
    // Clear visible level and break any in-progress exact-zero run while keeping gap & cumulative history.
    atomic_store_explicit(&state->levelDBFSBits, float_to_bits(kSilenceDBFS), memory_order_relaxed);
    reset_zero_runs_audio_thread(state);
    atomic_store_explicit(&state->zeroRunBreakRequested, true, memory_order_release);
}

void mic_rt_clear_level(MicRTState *state) {
    atomic_store_explicit(&state->levelDBFSBits, float_to_bits(kSilenceDBFS), memory_order_relaxed);
}

void mic_rt_break_zero_run(MicRTState *state) {
    atomic_store_explicit(&state->currentExactZeroUnmutedRunNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->zeroRunBreakRequested, true, memory_order_release);
}

void mic_rt_set_background_active(MicRTState *state, bool active, uint64_t nowNs) {
    if (active) {
        atomic_store_explicit(&state->bgEnteredNs, nowNs, memory_order_relaxed);
        atomic_fetch_add_explicit(&state->bgActiveEpoch, 1, memory_order_release);
        atomic_store_explicit(&state->bgActive, true, memory_order_release);
    } else {
        atomic_store_explicit(&state->bgActive, false, memory_order_release);
    }
}

void mic_rt_reset_stats(MicRTState *state) {
    atomic_store_explicit(&state->levelDBFSBits, float_to_bits(kSilenceDBFS), memory_order_relaxed);
    atomic_store_explicit(&state->callbackCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->firstCallbackNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastCallbackNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->longestGapNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->gapsOver1sCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastGapNs, 0, memory_order_relaxed);

    state->completedRenderedAudioSeconds = 0.0;
    state->currentRateRenderedFrames = 0;
    atomic_store_explicit(&state->renderedAudioNs, 0, memory_order_relaxed);
    state->completedMutedAudioSeconds = 0.0;
    state->currentRateMutedFrames = 0;
    atomic_store_explicit(&state->mutedAudioNs, 0, memory_order_relaxed);

    atomic_store_explicit(&state->minFrameCount, UINT32_MAX, memory_order_relaxed);
    atomic_store_explicit(&state->maxFrameCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastFrameCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->totalFrames, 0, memory_order_relaxed);
    for (int i = 0; i < MIC_RT_FRAME_SIZE_SLOTS; i++) {
        atomic_store_explicit(&state->bucketFrames[i], 0, memory_order_relaxed);
        atomic_store_explicit(&state->bucketSampleRates[i], 0, memory_order_relaxed);
        atomic_store_explicit(&state->bucketCounts[i], 0, memory_order_relaxed);
    }
    atomic_store_explicit(&state->overflowFrameSizeCount, 0, memory_order_relaxed);

    atomic_store_explicit(&state->exactZeroUnmutedCallbacks, 0, memory_order_relaxed);
    state->completedExactZeroSeconds = 0.0;
    state->currentRateExactZeroFrames = 0;
    state->currentZeroRunFrames = 0;
    state->currentZeroRunFlagged = false;
    atomic_store_explicit(&state->zeroRunBreakRequested, false, memory_order_relaxed);
    atomic_store_explicit(&state->totalExactZeroUnmutedNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->currentExactZeroUnmutedRunNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->longestExactZeroUnmutedRunNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->exactZeroRunsOver1sCount, 0, memory_order_relaxed);

    atomic_store_explicit(&state->silentOutputCallbackCount, 0, memory_order_relaxed);

    atomic_store_explicit(&state->renderErrorCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastRenderError, noErr, memory_order_relaxed);
    atomic_store_explicit(&state->lastRenderErrorNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->oversizedBufferCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->lastRejectedFrameCount, 0, memory_order_relaxed);

    atomic_store_explicit(&state->bgActive, false, memory_order_relaxed);
    atomic_store_explicit(&state->bgActiveEpoch, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgEnteredNs, 0, memory_order_relaxed);
    state->bgObservedEpoch = 0;
    atomic_store_explicit(&state->bgStatsEpoch, 0, memory_order_relaxed);
    state->bgCompletedAudioSeconds = 0.0;
    state->bgCurrentRateFrames = 0;
    state->bgCompletedMutedSeconds = 0.0;
    state->bgCurrentRateMutedFrames = 0;
    state->bgAccumRate = state->sampleRate;
    state->bgCompletedExactZeroSeconds = 0.0;
    state->bgCurrentRateExactZeroFrames = 0;
    state->bgCurrentZeroRunFrames = 0;
    state->bgCurrentZeroRunFlagged = false;
    atomic_store_explicit(&state->bgCallbackCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgLastCallbackNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgRenderedAudioNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgMutedAudioNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgLongestGapNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgGapsOver1sCount, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgTotalExactZeroUnmutedNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgLongestExactZeroUnmutedRunNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->bgExactZeroRunsOver1sCount, 0, memory_order_relaxed);
}

void mic_rt_set_muted(MicRTState *state, bool muted) {
    atomic_store_explicit(&state->muted, muted, memory_order_relaxed);
}

bool mic_rt_is_muted(MicRTStateRef state) {
    return atomic_load_explicit(&state->muted, memory_order_relaxed);
}

static inline void mic_rt_quiesce_pause(uint32_t spinCount) {
    if (spinCount < 64) {
#if defined(__aarch64__) || defined(__arm64__)
        __asm__ volatile("yield" ::: "memory");
#elif defined(__x86_64__) || defined(__i386__)
        __asm__ volatile("pause" ::: "memory");
#else
        sched_yield();
#endif
    } else if (spinCount < 128) {
        sched_yield();
    } else {
        struct timespec ts = {0, 100000}; // 100 us
        nanosleep(&ts, NULL);
    }
}

void *mic_rt_replace_sink_context(MicRTState *state, void *newContext) {
    pthread_mutex_lock(&state->sinkWriteMutex);

    uint32_t curIdx = atomic_load_explicit(&state->sinkActiveIndex, memory_order_relaxed) & 1U;
    uint32_t nextIdx = curIdx ^ 1U;

    // Wait for any stray reader backing out of nextIdx (which is closed) before preparing it.
    uint32_t prepSpin = 0;
    while ((atomic_load_explicit(&state->sinkSlots[nextIdx].state, memory_order_acquire) & kSinkSlotCountMask) != 0) {
        mic_rt_quiesce_pause(prepSpin++);
    }

    // Publish the new context into nextIdx, open nextIdx, and redirect new readers to nextIdx.
    atomic_store_explicit(&state->sinkSlots[nextIdx].context, newContext, memory_order_relaxed);
    atomic_fetch_or_explicit(&state->sinkSlots[nextIdx].state, kSinkSlotOpenBit, memory_order_release);
    atomic_store_explicit(&state->sinkActiveIndex, nextIdx, memory_order_release);

    // Close curIdx so no new audio callback can observe oldContext, then wait for all active readers to exit.
    atomic_fetch_and_explicit(&state->sinkSlots[curIdx].state, ~kSinkSlotOpenBit, memory_order_acq_rel);
    uint32_t drainSpin = 0;
    while ((atomic_load_explicit(&state->sinkSlots[curIdx].state, memory_order_acquire) & kSinkSlotCountMask) != 0) {
        mic_rt_quiesce_pause(drainSpin++);
    }

    void *oldContext = atomic_exchange_explicit(&state->sinkSlots[curIdx].context, NULL, memory_order_relaxed);

    pthread_mutex_unlock(&state->sinkWriteMutex);
    return oldContext;
}

void mic_rt_set_sink_context(MicRTState *state, void *context) {
    (void)mic_rt_replace_sink_context(state, context);
}

uint64_t mic_rt_now_ns(MicRTStateRef state) {
    uint64_t ticks = mach_continuous_time();
    __uint128_t scaled = ((__uint128_t)ticks * (__uint128_t)state->timebaseNumer) / (__uint128_t)state->timebaseDenom;
    return (uint64_t)scaled;
}

float mic_rt_level_dbfs(MicRTStateRef state) {
    uint32_t bits = atomic_load_explicit(&state->levelDBFSBits, memory_order_relaxed);
    return bits_to_float(bits);
}

MicRTMetricsSnapshot mic_rt_snapshot(MicRTStateRef state) {
    MicRTMetricsSnapshot snap;
    memset(&snap, 0, sizeof(snap));

    snap.callbackCount = atomic_load_explicit(&state->callbackCount, memory_order_acquire);
    snap.firstCallbackNs = atomic_load_explicit(&state->firstCallbackNs, memory_order_relaxed);
    snap.lastCallbackNs = atomic_load_explicit(&state->lastCallbackNs, memory_order_relaxed);
    snap.longestGapNs = atomic_load_explicit(&state->longestGapNs, memory_order_relaxed);
    snap.gapsOver1sCount = atomic_load_explicit(&state->gapsOver1sCount, memory_order_relaxed);
    snap.lastGapNs = atomic_load_explicit(&state->lastGapNs, memory_order_relaxed);
    snap.renderedAudioNs = atomic_load_explicit(&state->renderedAudioNs, memory_order_relaxed);
    snap.mutedAudioNs = atomic_load_explicit(&state->mutedAudioNs, memory_order_relaxed);

    snap.renderErrorCount = atomic_load_explicit(&state->renderErrorCount, memory_order_relaxed);
    snap.lastRenderError = (OSStatus)atomic_load_explicit(&state->lastRenderError, memory_order_relaxed);
    snap.lastRenderErrorNs = atomic_load_explicit(&state->lastRenderErrorNs, memory_order_relaxed);
    snap.oversizedBufferCount = atomic_load_explicit(&state->oversizedBufferCount, memory_order_relaxed);
    snap.lastRejectedFrameCount = atomic_load_explicit(&state->lastRejectedFrameCount, memory_order_relaxed);
    snap.bufferCapacityFrames = state->bufferCapacityFrames;

    snap.levelDBFS = mic_rt_level_dbfs(state);

    uint32_t minFrames = atomic_load_explicit(&state->minFrameCount, memory_order_relaxed);
    snap.minFrameCount = (snap.callbackCount > 0 && minFrames != UINT32_MAX) ? minFrames : 0;
    snap.maxFrameCount = atomic_load_explicit(&state->maxFrameCount, memory_order_relaxed);
    snap.lastFrameCount = atomic_load_explicit(&state->lastFrameCount, memory_order_relaxed);
    snap.totalFrames = atomic_load_explicit(&state->totalFrames, memory_order_relaxed);
    snap.overflowFrameSizeCount = atomic_load_explicit(&state->overflowFrameSizeCount, memory_order_relaxed);

    uint32_t count = 0;
    for (int i = 0; i < MIC_RT_FRAME_SIZE_SLOTS; i++) {
        uint32_t frames = atomic_load_explicit(&state->bucketFrames[i], memory_order_acquire);
        if (frames == 0) {
            break;
        }
        uint32_t rateHz = atomic_load_explicit(&state->bucketSampleRates[i], memory_order_relaxed);
        uint64_t hits = atomic_load_explicit(&state->bucketCounts[i], memory_order_relaxed);
        snap.bucketFrames[count] = frames;
        snap.bucketSampleRates[count] = rateHz;
        snap.bucketCounts[count] = hits;
        count++;
    }
    snap.bucketCount = count;

    snap.exactZeroUnmutedCallbacks = atomic_load_explicit(&state->exactZeroUnmutedCallbacks, memory_order_relaxed);
    snap.totalExactZeroUnmutedNs = atomic_load_explicit(&state->totalExactZeroUnmutedNs, memory_order_relaxed);
    snap.currentExactZeroUnmutedRunNs = atomic_load_explicit(&state->currentExactZeroUnmutedRunNs, memory_order_relaxed);
    snap.longestExactZeroUnmutedRunNs = atomic_load_explicit(&state->longestExactZeroUnmutedRunNs, memory_order_relaxed);
    snap.exactZeroRunsOver1sCount = atomic_load_explicit(&state->exactZeroRunsOver1sCount, memory_order_relaxed);

    snap.silentOutputCallbackCount = atomic_load_explicit(&state->silentOutputCallbackCount, memory_order_relaxed);

    snap.bgActiveEpoch = atomic_load_explicit(&state->bgActiveEpoch, memory_order_acquire);
    snap.bgStatsEpoch = atomic_load_explicit(&state->bgStatsEpoch, memory_order_acquire);
    snap.bgEnteredNs = atomic_load_explicit(&state->bgEnteredNs, memory_order_relaxed);
    if (snap.bgActiveEpoch != 0 && snap.bgStatsEpoch == snap.bgActiveEpoch) {
        snap.bgCallbackCount = atomic_load_explicit(&state->bgCallbackCount, memory_order_relaxed);
        snap.bgLastCallbackNs = atomic_load_explicit(&state->bgLastCallbackNs, memory_order_relaxed);
        snap.bgRenderedAudioNs = atomic_load_explicit(&state->bgRenderedAudioNs, memory_order_relaxed);
        snap.bgMutedAudioNs = atomic_load_explicit(&state->bgMutedAudioNs, memory_order_relaxed);
        snap.bgLongestGapNs = atomic_load_explicit(&state->bgLongestGapNs, memory_order_relaxed);
        snap.bgGapsOver1sCount = atomic_load_explicit(&state->bgGapsOver1sCount, memory_order_relaxed);
        snap.bgTotalExactZeroUnmutedNs = atomic_load_explicit(&state->bgTotalExactZeroUnmutedNs, memory_order_relaxed);
        snap.bgLongestExactZeroUnmutedRunNs = atomic_load_explicit(&state->bgLongestExactZeroUnmutedRunNs, memory_order_relaxed);
        snap.bgExactZeroRunsOver1sCount = atomic_load_explicit(&state->bgExactZeroRunsOver1sCount, memory_order_relaxed);
    }

    return snap;
}

static inline void mic_rt_record_frame_size(MicRTState *state, uint32_t frameCount, uint32_t sampleRateHz) {
    uint32_t curMin = atomic_load_explicit(&state->minFrameCount, memory_order_relaxed);
    if (frameCount < curMin) {
        atomic_store_explicit(&state->minFrameCount, frameCount, memory_order_relaxed);
    }
    uint32_t curMax = atomic_load_explicit(&state->maxFrameCount, memory_order_relaxed);
    if (frameCount > curMax) {
        atomic_store_explicit(&state->maxFrameCount, frameCount, memory_order_relaxed);
    }
    atomic_store_explicit(&state->lastFrameCount, frameCount, memory_order_relaxed);
    atomic_fetch_add_explicit(&state->totalFrames, (uint64_t)frameCount, memory_order_relaxed);

    bool placed = false;
    for (int i = 0; i < MIC_RT_FRAME_SIZE_SLOTS; i++) {
        uint32_t existingFrames = atomic_load_explicit(&state->bucketFrames[i], memory_order_relaxed);
        if (existingFrames == 0) {
            atomic_store_explicit(&state->bucketSampleRates[i], sampleRateHz, memory_order_relaxed);
            atomic_store_explicit(&state->bucketCounts[i], 1, memory_order_relaxed);
            atomic_store_explicit(&state->bucketFrames[i], frameCount, memory_order_release);
            placed = true;
            break;
        }
        uint32_t existingRate = atomic_load_explicit(&state->bucketSampleRates[i], memory_order_relaxed);
        if (existingFrames == frameCount && existingRate == sampleRateHz) {
            atomic_fetch_add_explicit(&state->bucketCounts[i], 1, memory_order_relaxed);
            placed = true;
            break;
        }
    }
    if (!placed) {
        atomic_fetch_add_explicit(&state->overflowFrameSizeCount, 1, memory_order_relaxed);
    }
}

void mic_rt_record_render_error(
    MicRTState *state,
    OSStatus status,
    uint32_t rejectedFrames,
    uint64_t nowNs
) {
    atomic_fetch_add_explicit(&state->renderErrorCount, 1, memory_order_relaxed);
    atomic_store_explicit(&state->lastRenderError, (int32_t)status, memory_order_relaxed);
    atomic_store_explicit(&state->lastRenderErrorNs, nowNs, memory_order_relaxed);
    if (rejectedFrames > 0) {
        atomic_fetch_add_explicit(&state->oversizedBufferCount, 1, memory_order_relaxed);
        atomic_store_explicit(&state->lastRejectedFrameCount, rejectedFrames, memory_order_relaxed);
    }
    // Break any active exact-zero run on render failure.
    atomic_store_explicit(&state->currentExactZeroUnmutedRunNs, 0, memory_order_relaxed);
    atomic_store_explicit(&state->zeroRunBreakRequested, true, memory_order_release);
}

void mic_rt_process_samples(
    MicRTState *state,
    int16_t *samples,
    uint32_t frameCount,
    uint64_t hostTime,
    uint64_t nowNs
) {
    if (state == NULL || samples == NULL || frameCount == 0 || state->channels != 1) {
        return;
    }

    double rate = state->sampleRate > 0.0 ? state->sampleRate : 48000.0;
    uint32_t rateHz = (uint32_t)llround(rate);

    // Honor any pending zero-run break (from detach/restart/render failure).
    if (atomic_exchange_explicit(&state->zeroRunBreakRequested, false, memory_order_acquire)) {
        reset_zero_runs_audio_thread(state);
    }

    // Compute inter-callback gap FIRST so discontinuities break any active exact-zero run.
    uint64_t prevNs = atomic_load_explicit(&state->lastCallbackNs, memory_order_relaxed);
    uint64_t gapNs = 0;
    bool hasPrev = (prevNs != 0 && nowNs >= prevNs);
    if (hasPrev) {
        gapNs = nowNs - prevNs;
        uint64_t expectedCbNs = seconds_to_ns((double)frameCount / rate);
        uint64_t discontinuityCutoffNs = expectedCbNs * 4ULL;
        if (discontinuityCutoffNs < kMinDiscontinuityGapNs) {
            discontinuityCutoffNs = kMinDiscontinuityGapNs;
        }
        if (gapNs > discontinuityCutoffNs) {
            reset_zero_runs_audio_thread(state);
        }
    }

    // Measure input level and detect exact-zero input before mute.
    double sumSq = 0.0;
    bool allZero = true;
    for (uint32_t i = 0; i < frameCount; i++) {
        int16_t s = samples[i];
        if (s != 0) {
            allZero = false;
        }
        double normalized = (double)s / 32768.0;
        sumSq += normalized * normalized;
    }
    double rms = sqrt(sumSq / (double)frameCount);
    float dbfs = (rms > 1e-6) ? (float)(20.0 * log10(rms)) : kSilenceDBFS;
    if (dbfs > 0.0f) {
        dbfs = 0.0f;
    }
    atomic_store_explicit(&state->levelDBFSBits, float_to_bits(dbfs), memory_order_relaxed);

    bool isMuted = atomic_load_explicit(&state->muted, memory_order_relaxed);

    // Accumulate rendered audio duration using exact integer frame count at current sample rate.
    state->currentRateRenderedFrames += (uint64_t)frameCount;
    double totalRenderedSeconds = state->completedRenderedAudioSeconds
        + ((double)state->currentRateRenderedFrames / rate);
    atomic_store_explicit(&state->renderedAudioNs, seconds_to_ns(totalRenderedSeconds), memory_order_relaxed);

    // Accumulate muted audio duration separately using exact integer frame counts.
    if (isMuted) {
        state->currentRateMutedFrames += (uint64_t)frameCount;
        double totalMutedSeconds = state->completedMutedAudioSeconds
            + ((double)state->currentRateMutedFrames / rate);
        atomic_store_explicit(&state->mutedAudioNs, seconds_to_ns(totalMutedSeconds), memory_order_relaxed);
    }

    // Track exact-zero input duration while not muted using exact frame counts before converting to time.
    if (!isMuted && allZero) {
        state->currentRateExactZeroFrames += (uint64_t)frameCount;
        state->currentZeroRunFrames += (uint64_t)frameCount;

        double totalZeroSeconds = state->completedExactZeroSeconds
            + ((double)state->currentRateExactZeroFrames / rate);
        double runSeconds = (double)state->currentZeroRunFrames / rate;
        uint64_t runNs = seconds_to_ns(runSeconds);

        atomic_fetch_add_explicit(&state->exactZeroUnmutedCallbacks, 1, memory_order_relaxed);
        atomic_store_explicit(&state->totalExactZeroUnmutedNs, seconds_to_ns(totalZeroSeconds), memory_order_relaxed);
        atomic_store_explicit(&state->currentExactZeroUnmutedRunNs, runNs, memory_order_relaxed);

        uint64_t longestRunNs = atomic_load_explicit(&state->longestExactZeroUnmutedRunNs, memory_order_relaxed);
        if (runNs > longestRunNs) {
            atomic_store_explicit(&state->longestExactZeroUnmutedRunNs, runNs, memory_order_relaxed);
        }

        // Exact frame comparison avoids per-buffer nanosecond rounding crossing 1.0s prematurely.
        if (!state->currentZeroRunFlagged && (double)state->currentZeroRunFrames > rate) {
            state->currentZeroRunFlagged = true;
            atomic_fetch_add_explicit(&state->exactZeroRunsOver1sCount, 1, memory_order_relaxed);
        }
    } else {
        state->currentZeroRunFrames = 0;
        state->currentZeroRunFlagged = false;
        atomic_store_explicit(&state->currentExactZeroUnmutedRunNs, 0, memory_order_relaxed);
    }

    // Mute by zeroing samples while keeping capture running.
    if (isMuted) {
        memset(samples, 0, (size_t)frameCount * sizeof(int16_t));
    }

    // Record callback frame-size spread bucketed by (frames, sampleRateHz).
    mic_rt_record_frame_size(state, frameCount, rateHz);

    // Update lock-free inter-callback gap metrics.
    if (atomic_load_explicit(&state->firstCallbackNs, memory_order_relaxed) == 0) {
        atomic_store_explicit(&state->firstCallbackNs, nowNs, memory_order_relaxed);
    }
    if (hasPrev) {
        atomic_store_explicit(&state->lastGapNs, gapNs, memory_order_relaxed);

        uint64_t currentLongest = atomic_load_explicit(&state->longestGapNs, memory_order_relaxed);
        if (gapNs > currentLongest) {
            atomic_store_explicit(&state->longestGapNs, gapNs, memory_order_relaxed);
        }

        if (gapNs > kOneSecondNs) {
            atomic_fetch_add_explicit(&state->gapsOver1sCount, 1, memory_order_relaxed);
        }
    }
    atomic_store_explicit(&state->lastCallbackNs, nowNs, memory_order_relaxed);

    // Update lock-free per-background-interval counters when in background.
    if (atomic_load_explicit(&state->bgActive, memory_order_acquire)) {
        uint64_t targetEpoch = atomic_load_explicit(&state->bgActiveEpoch, memory_order_acquire);
        if (targetEpoch != 0) {
            if (state->bgObservedEpoch != targetEpoch) {
                state->bgCompletedAudioSeconds = 0.0;
                state->bgCurrentRateFrames = 0;
                state->bgCompletedMutedSeconds = 0.0;
                state->bgCurrentRateMutedFrames = 0;
                state->bgAccumRate = rate;
                state->bgCompletedExactZeroSeconds = 0.0;
                state->bgCurrentRateExactZeroFrames = 0;
                state->bgCurrentZeroRunFrames = 0;
                state->bgCurrentZeroRunFlagged = false;
                atomic_store_explicit(&state->bgCallbackCount, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgLastCallbackNs, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgRenderedAudioNs, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgMutedAudioNs, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgLongestGapNs, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgGapsOver1sCount, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgTotalExactZeroUnmutedNs, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgLongestExactZeroUnmutedRunNs, 0, memory_order_relaxed);
                atomic_store_explicit(&state->bgExactZeroRunsOver1sCount, 0, memory_order_relaxed);
                state->bgObservedEpoch = targetEpoch;
            }

            if (state->bgAccumRate > 0.0 && fabs(state->bgAccumRate - rate) > 0.5) {
                state->bgCompletedAudioSeconds += (double)state->bgCurrentRateFrames / state->bgAccumRate;
                state->bgCurrentRateFrames = 0;
                state->bgCompletedMutedSeconds += (double)state->bgCurrentRateMutedFrames / state->bgAccumRate;
                state->bgCurrentRateMutedFrames = 0;
                state->bgCompletedExactZeroSeconds += (double)state->bgCurrentRateExactZeroFrames / state->bgAccumRate;
                state->bgCurrentRateExactZeroFrames = 0;
                state->bgCurrentZeroRunFrames = 0;
                state->bgCurrentZeroRunFlagged = false;
                state->bgAccumRate = rate;
            }

            uint64_t bgEnterNs = atomic_load_explicit(&state->bgEnteredNs, memory_order_relaxed);
            uint64_t bgGapNs = 0;
            bool recordBgGap = false;
            if (hasPrev) {
                if (prevNs >= bgEnterNs) {
                    bgGapNs = gapNs;
                    recordBgGap = true;
                } else if (nowNs >= bgEnterNs) {
                    uint64_t preEntryAge = bgEnterNs - prevNs;
                    bgGapNs = (preEntryAge <= kMinDiscontinuityGapNs) ? gapNs : (nowNs - bgEnterNs);
                    recordBgGap = true;
                }
            } else if (nowNs >= bgEnterNs && bgEnterNs != 0) {
                bgGapNs = nowNs - bgEnterNs;
                recordBgGap = true;
            }

            if (recordBgGap) {
                uint64_t curBgLongest = atomic_load_explicit(&state->bgLongestGapNs, memory_order_relaxed);
                if (bgGapNs > curBgLongest) {
                    atomic_store_explicit(&state->bgLongestGapNs, bgGapNs, memory_order_relaxed);
                }
                if (bgGapNs > kOneSecondNs) {
                    atomic_fetch_add_explicit(&state->bgGapsOver1sCount, 1, memory_order_relaxed);
                }
            }

            state->bgCurrentRateFrames += (uint64_t)frameCount;
            double bgRenderedSec = state->bgCompletedAudioSeconds + ((double)state->bgCurrentRateFrames / rate);
            atomic_store_explicit(&state->bgRenderedAudioNs, seconds_to_ns(bgRenderedSec), memory_order_relaxed);

            if (isMuted) {
                state->bgCurrentRateMutedFrames += (uint64_t)frameCount;
                double bgMutedSec = state->bgCompletedMutedSeconds + ((double)state->bgCurrentRateMutedFrames / rate);
                atomic_store_explicit(&state->bgMutedAudioNs, seconds_to_ns(bgMutedSec), memory_order_relaxed);
            }

            if (!isMuted && allZero) {
                state->bgCurrentRateExactZeroFrames += (uint64_t)frameCount;
                state->bgCurrentZeroRunFrames += (uint64_t)frameCount;
                double bgZeroTotalSec = state->bgCompletedExactZeroSeconds
                    + ((double)state->bgCurrentRateExactZeroFrames / rate);
                uint64_t bgZeroRunNs = seconds_to_ns((double)state->bgCurrentZeroRunFrames / rate);
                atomic_store_explicit(&state->bgTotalExactZeroUnmutedNs, seconds_to_ns(bgZeroTotalSec), memory_order_relaxed);
                uint64_t curBgLongestZero = atomic_load_explicit(&state->bgLongestExactZeroUnmutedRunNs, memory_order_relaxed);
                if (bgZeroRunNs > curBgLongestZero) {
                    atomic_store_explicit(&state->bgLongestExactZeroUnmutedRunNs, bgZeroRunNs, memory_order_relaxed);
                }
                if (!state->bgCurrentZeroRunFlagged && (double)state->bgCurrentZeroRunFrames > rate) {
                    state->bgCurrentZeroRunFlagged = true;
                    atomic_fetch_add_explicit(&state->bgExactZeroRunsOver1sCount, 1, memory_order_relaxed);
                }
            } else {
                state->bgCurrentZeroRunFrames = 0;
                state->bgCurrentZeroRunFlagged = false;
            }

            atomic_store_explicit(&state->bgLastCallbackNs, nowNs, memory_order_relaxed);
            atomic_fetch_add_explicit(&state->bgCallbackCount, 1, memory_order_relaxed);
            atomic_store_explicit(&state->bgStatsEpoch, targetEpoch, memory_order_release);
        }
    }

    atomic_fetch_add_explicit(&state->callbackCount, 1, memory_order_release);

    // Deliver PCM to sink without locks or allocation.
    if (state->sinkTrampoline != NULL) {
        for (;;) {
            uint32_t idx = atomic_load_explicit(&state->sinkActiveIndex, memory_order_acquire) & 1U;
            uint64_t prev = atomic_fetch_add_explicit(&state->sinkSlots[idx].state, 1, memory_order_acq_rel);
            if ((prev & kSinkSlotOpenBit) != 0) {
                void *sinkContext = atomic_load_explicit(&state->sinkSlots[idx].context, memory_order_relaxed);
                if (sinkContext != NULL) {
                    state->sinkTrampoline(sinkContext, samples, (int32_t)frameCount, state->sampleRate, state->channels, hostTime);
                }
                atomic_fetch_sub_explicit(&state->sinkSlots[idx].state, 1, memory_order_release);
                break;
            }
            atomic_fetch_sub_explicit(&state->sinkSlots[idx].state, 1, memory_order_release);
        }
    }
}

void mic_rt_set_render_proc_for_testing(MicRTState *state, MicRTRenderProc proc) {
    state->renderProc = proc != NULL ? proc : AudioUnitRender;
}

OSStatus mic_rt_input_callback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData
) {
    (void)inBusNumber;
    (void)ioData;

    MicRTState *state = (MicRTState *)inRefCon;
    if (state == NULL || state->audioUnit == NULL || state->pcmBuffer == NULL) {
        return noErr;
    }

    uint64_t nowNs = mic_rt_now_ns(state);

    if (state->channels != 1) {
        mic_rt_record_render_error(state, kAudioUnitErr_FormatNotSupported, 0, nowNs);
        return kAudioUnitErr_FormatNotSupported;
    }

    if (inNumberFrames == 0 || inNumberFrames > state->bufferCapacityFrames) {
        mic_rt_record_render_error(
            state,
            kAudioUnitErr_TooManyFramesToProcess,
            inNumberFrames > state->bufferCapacityFrames ? inNumberFrames : 0,
            nowNs
        );
        return kAudioUnitErr_TooManyFramesToProcess;
    }

    const uint32_t byteSize = inNumberFrames * (uint32_t)sizeof(int16_t);
    const uint32_t capacityBytes = state->bufferCapacityFrames * (uint32_t)sizeof(int16_t);
    if (byteSize > capacityBytes) {
        mic_rt_record_render_error(
            state,
            kAudioUnitErr_TooManyFramesToProcess,
            inNumberFrames,
            nowNs
        );
        return kAudioUnitErr_TooManyFramesToProcess;
    }

    AudioBufferList bufferList;
    bufferList.mNumberBuffers = 1;
    bufferList.mBuffers[0].mNumberChannels = 1;
    bufferList.mBuffers[0].mDataByteSize = byteSize;
    bufferList.mBuffers[0].mData = state->pcmBuffer;

    uint64_t acquisitionHostTime = mach_absolute_time();

    OSStatus status = state->renderProc(
        state->audioUnit,
        ioActionFlags,
        inTimeStamp,
        1,
        inNumberFrames,
        &bufferList
    );

    if (status != noErr) {
        mic_rt_record_render_error(state, status, 0, nowNs);
        return status;
    }

    uint64_t hostTime = (inTimeStamp != NULL && (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid) != 0 && inTimeStamp->mHostTime != 0)
        ? inTimeStamp->mHostTime
        : acquisitionHostTime;

    mic_rt_process_samples(state, state->pcmBuffer, inNumberFrames, hostTime, nowNs);
    return noErr;
}

OSStatus mic_rt_silent_output_callback(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData
) {
    (void)inTimeStamp;
    (void)inBusNumber;
    (void)inNumberFrames;

    if (inRefCon != NULL) {
        MicRTState *state = (MicRTState *)inRefCon;
        atomic_fetch_add_explicit(&state->silentOutputCallbackCount, 1, memory_order_relaxed);
    }

    if (ioData != NULL) {
        for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
            if (ioData->mBuffers[i].mData != NULL && ioData->mBuffers[i].mDataByteSize > 0) {
                memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
            }
        }
    }
    if (ioActionFlags != NULL) {
        *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    return noErr;
}
