// SPDX-License-Identifier: MIT

#ifndef CMIC_CAPTURE_RT_H
#define CMIC_CAPTURE_RT_H

#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MIC_RT_FRAME_SIZE_SLOTS 16

typedef void (*MicRTSinkTrampoline)(
    void * _Nonnull context,
    const int16_t * _Nonnull samples,
    int32_t frameCount,
    double sampleRate,
    int32_t channels,
    uint64_t hostTime
);

typedef struct MicRTMetricsSnapshot {
    uint64_t callbackCount;
    uint64_t firstCallbackNs;
    uint64_t lastCallbackNs;
    uint64_t longestGapNs;
    uint64_t gapsOver1sCount;
    uint64_t lastGapNs;
    uint64_t renderedAudioNs;
    uint64_t mutedAudioNs;

    uint64_t renderErrorCount;
    OSStatus lastRenderError;
    uint64_t lastRenderErrorNs;
    uint64_t oversizedBufferCount;
    uint32_t lastRejectedFrameCount;
    uint32_t bufferCapacityFrames;

    float levelDBFS;

    uint32_t minFrameCount;
    uint32_t maxFrameCount;
    uint32_t lastFrameCount;
    uint64_t totalFrames;
    uint32_t bucketFrames[MIC_RT_FRAME_SIZE_SLOTS];
    uint32_t bucketSampleRates[MIC_RT_FRAME_SIZE_SLOTS];
    uint64_t bucketCounts[MIC_RT_FRAME_SIZE_SLOTS];
    uint32_t bucketCount;
    uint64_t overflowFrameSizeCount;

    uint64_t exactZeroUnmutedCallbacks;
    uint64_t totalExactZeroUnmutedNs;
    uint64_t currentExactZeroUnmutedRunNs;
    uint64_t longestExactZeroUnmutedRunNs;
    uint64_t exactZeroRunsOver1sCount;

    uint64_t silentOutputCallbackCount;

    // Lock-free background interval metrics for the active background epoch.
    uint64_t bgActiveEpoch;
    uint64_t bgStatsEpoch;
    uint64_t bgEnteredNs;
    uint64_t bgCallbackCount;
    uint64_t bgLastCallbackNs;
    uint64_t bgRenderedAudioNs;
    uint64_t bgMutedAudioNs;
    uint64_t bgLongestGapNs;
    uint64_t bgGapsOver1sCount;
    uint64_t bgTotalExactZeroUnmutedNs;
    uint64_t bgLongestExactZeroUnmutedRunNs;
    uint64_t bgExactZeroRunsOver1sCount;
} MicRTMetricsSnapshot;

typedef struct MicRTState *MicRTStateRef;

/// Standalone monotonic continuous clock in nanoseconds using mach_continuous_time().
uint64_t mic_rt_continuous_now_ns(void);

/// Allocates a real-time capture state and its pre-allocated PCM buffer on the control thread.
MicRTStateRef _Nullable mic_rt_state_create(uint32_t bufferCapacityFrames, MicRTSinkTrampoline _Nullable trampoline);

/// Frees the state and its PCM buffer. Must only be called after any AudioUnit using it is stopped and disposed.
void mic_rt_state_destroy(MicRTStateRef _Nullable state);

/// Returns the current pre-allocated PCM buffer capacity in frames.
uint32_t mic_rt_buffer_capacity_frames(MicRTStateRef _Nonnull state);

/// Resizes the pre-allocated PCM buffer off the audio thread. Must only be called when no AudioUnit is attached/running.
bool mic_rt_resize_buffer(MicRTStateRef _Nonnull state, uint32_t newCapacityFrames);

/// Sets format metadata without attaching an AudioUnit (also folds accumulated frame counts on sample-rate changes).
/// Only mono (`channels == 1`) with a finite positive sample rate is supported; returns false otherwise without mutating state.
bool mic_rt_set_format(MicRTStateRef _Nonnull state, double sampleRate, int32_t channels);

/// Attaches the AudioUnit and format before AudioOutputUnitStart is called.
/// Only mono (`channels == 1`) with a finite positive sample rate is supported; returns false otherwise without attaching.
bool mic_rt_attach_unit(MicRTStateRef _Nonnull state, AudioUnit _Nonnull audioUnit, double sampleRate, int32_t channels);

/// Detaches the AudioUnit after AudioOutputUnitStop and AudioComponentInstanceDispose.
/// Clears visible level and breaks any in-progress exact-zero run while preserving gap and cumulative history.
void mic_rt_detach_unit(MicRTStateRef _Nonnull state);

/// Clears the visible level meter back to silence (-120 dBFS).
void mic_rt_clear_level(MicRTStateRef _Nonnull state);

/// Requests breaking the current exact-zero run without erasing cumulative totals or historical maxima.
void mic_rt_break_zero_run(MicRTStateRef _Nonnull state);

/// Marks entry into or exit from a background interval for lock-free per-interval tracking.
void mic_rt_set_background_active(MicRTStateRef _Nonnull state, bool active, uint64_t nowNs);

/// Resets gap, frame-size, exact-zero, render-error, background, and level counters.
/// Must only be called while no AudioUnit is running.
void mic_rt_reset_stats(MicRTStateRef _Nonnull state);

/// Atomically sets mute state (read lock-free on the audio thread).
void mic_rt_set_muted(MicRTStateRef _Nonnull state, bool muted);

/// Atomically reads mute state.
bool mic_rt_is_muted(MicRTStateRef _Nonnull state);

/// Atomically replaces the opaque sink context pointer (NULL disables sink delivery) and waits
/// until every in-flight audio callback that observed the previous context has exited it.
/// Returns the previous context pointer, which can never be called again and is safe to release immediately.
/// Lock-free and allocation-free on the audio thread; must not be called from inside the sink callback.
void * _Nullable mic_rt_replace_sink_context(MicRTStateRef _Nonnull state, void * _Nullable newContext);

/// Backward-compatible wrapper around mic_rt_replace_sink_context that discards the previous context pointer.
void mic_rt_set_sink_context(MicRTStateRef _Nonnull state, void * _Nullable context);

/// Reads a consistent lock-free snapshot of real-time metrics.
MicRTMetricsSnapshot mic_rt_snapshot(MicRTStateRef _Nonnull state);

/// Reads the latest pre-mute level in dBFS.
float mic_rt_level_dbfs(MicRTStateRef _Nonnull state);

/// Returns monotonic time in nanoseconds using mach_continuous_time().
uint64_t mic_rt_now_ns(MicRTStateRef _Nonnull state);

typedef OSStatus (*MicRTRenderProc)(AudioUnit _Nonnull, AudioUnitRenderActionFlags * _Nonnull, const AudioTimeStamp * _Nonnull, UInt32, UInt32, AudioBufferList * _Nonnull);
void mic_rt_set_render_proc_for_testing(MicRTStateRef _Nonnull state, MicRTRenderProc _Nullable proc);

/// Core Audio input callback (lock-free, allocation-free, zero Swift/ObjC runtime calls).
OSStatus mic_rt_input_callback(
    void * _Nonnull inRefCon,
    AudioUnitRenderActionFlags * _Nonnull ioActionFlags,
    const AudioTimeStamp * _Nonnull inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData
);

/// Silent output render callback for VoiceProcessingIO bus 0 when output bus remains enabled.
OSStatus mic_rt_silent_output_callback(
    void * _Nonnull inRefCon,
    AudioUnitRenderActionFlags * _Nonnull ioActionFlags,
    const AudioTimeStamp * _Nonnull inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData
);

/// Pure sample & gap processing entry point (called by mic_rt_input_callback and directly testable in unit tests).
void mic_rt_process_samples(
    MicRTStateRef _Nonnull state,
    int16_t * _Nonnull samples,
    uint32_t frameCount,
    uint64_t hostTime,
    uint64_t nowNs
);

/// Records a simulated render error or oversized buffer rejection (for unit testing without live Core Audio hardware).
void mic_rt_record_render_error(
    MicRTStateRef _Nonnull state,
    OSStatus status,
    uint32_t rejectedFrames,
    uint64_t nowNs
);

#ifdef __cplusplus
}
#endif

#endif /* CMIC_CAPTURE_RT_H */
