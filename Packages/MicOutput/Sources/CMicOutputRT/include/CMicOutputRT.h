// SPDX-License-Identifier: MIT

#ifndef CMIC_OUTPUT_RT_H
#define CMIC_OUTPUT_RT_H

#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*MicOutputRTPullTrampoline)(
    void * _Nonnull context,
    int16_t * _Nonnull samples,
    int32_t frameCount,
    double sampleRate,
    int32_t channels
);

typedef struct MicOutputRTMetricsSnapshot {
    uint64_t callbackCount;
    uint64_t drainCallbackCount;
    uint64_t totalFramesRendered;
    uint64_t totalFramesDrained;
    uint64_t longestGapNs;
    uint64_t lastGapNs;
    uint64_t longestCallbackDurationNs;
    uint64_t lastCallbackDurationNs;
    uint64_t renderErrorCount;
    OSStatus lastRenderError;
    float levelDBFS;
} MicOutputRTMetricsSnapshot;

typedef struct MicOutputRTState *MicOutputRTStateRef;

/// Allocates real-time output state and its pre-allocated drain buffer on the control thread.
MicOutputRTStateRef _Nullable mic_output_rt_state_create(
    double sampleRate,
    int32_t channels,
    uint32_t drainCapacityFrames,
    MicOutputRTPullTrampoline _Nullable trampoline
);

/// Frees the state and its pre-allocated drain buffer.
/// Must only be called after both render and drain callbacks are stopped and quiesced,
/// and after replacing the pull context with NULL.
void mic_output_rt_state_destroy(MicOutputRTStateRef _Nullable state);

/// Atomically installs a new pull context and blocks on the writer side ONLY until
/// no active render or drain callback can possibly still invoke or observe the previous context.
/// Returns the previous context so the caller can release it safely.
/// Never locks or blocks the real-time callback thread.
/// Must NOT be called synchronously from inside the pull callback itself.
void * _Nullable mic_output_rt_replace_pull(
    MicOutputRTStateRef _Nonnull state,
    void * _Nullable newContext
);

/// Enables or disables IO render callback invocation of the pull.
void mic_output_rt_set_render_enabled(MicOutputRTStateRef _Nonnull state, bool enabled);

/// Returns whether IO render callback invocation of the pull is currently enabled.
bool mic_output_rt_is_render_enabled(MicOutputRTStateRef _Nonnull state);

/// Waits until all in-flight IO render callbacks have exited.
void mic_output_rt_wait_render_quiescent(MicOutputRTStateRef _Nonnull state);

/// Enables or disables drain timer invocation of the pull.
void mic_output_rt_set_drain_enabled(MicOutputRTStateRef _Nonnull state, bool enabled);

/// Sets the active drain timer generation (0 disables; non-zero identifies the active timer).
void mic_output_rt_set_drain_generation(MicOutputRTStateRef _Nonnull state, uint64_t generation);

/// Resets callback metrics and silence level. Call when starting a fresh output session.
void mic_output_rt_reset_stats(MicOutputRTStateRef _Nonnull state);

/// Resets only the inter-callback gap anchor so an intentional stop/start gap is not counted.
void mic_output_rt_reset_gap_anchor(MicOutputRTStateRef _Nonnull state);

/// Reads a lock-free snapshot of real-time metrics.
MicOutputRTMetricsSnapshot mic_output_rt_snapshot(MicOutputRTStateRef _Nonnull state);

/// Reads only the atomic render callback counter without touching the render path.
uint64_t mic_output_rt_callback_count(MicOutputRTStateRef _Nonnull state);

/// Reads the latest audio level in dBFS (-120.0 when silent).
float mic_output_rt_level_dbfs(MicOutputRTStateRef _Nonnull state);

/// Returns monotonic time in nanoseconds using mach_absolute_time().
uint64_t mic_output_rt_now_ns(MicOutputRTStateRef _Nonnull state);

/// Returns monotonic timestamp (ns) of the most recent pull invocation (render or drain), or 0 if none.
uint64_t mic_output_rt_last_pull_ns(MicOutputRTStateRef _Nonnull state);

/// Executes one drain tick into the pre-allocated scratch buffer (zero allocations, zero locks).
/// Returns true if a pull callback was invoked, false otherwise.
bool mic_output_rt_drain_tick(MicOutputRTStateRef _Nonnull state, uint32_t frameCount);

/// Executes one drain tick only if the current drain generation matches `expectedGeneration`
/// (non-zero). Stale ticks from cancelled timers are ignored lock-free.
bool mic_output_rt_drain_tick_for_generation(
    MicOutputRTStateRef _Nonnull state,
    uint32_t frameCount,
    uint64_t expectedGeneration
);

/// Core render processing path for interleaved Int16 PCM (also usable directly in unit tests).
OSStatus mic_output_rt_process_buffer(
    MicOutputRTStateRef _Nonnull state,
    int16_t * _Nonnull samples,
    uint32_t frameCount,
    AudioUnitRenderActionFlags * _Nullable ioActionFlags
);

/// AUHAL render callback (lock-free, allocation-free, zero ObjC/Swift runtime calls when pull is NULL).
OSStatus mic_output_rt_render_callback(
    void * _Nonnull inRefCon,
    AudioUnitRenderActionFlags * _Nonnull ioActionFlags,
    const AudioTimeStamp * _Nonnull inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData
);

#ifdef __cplusplus
}
#endif

#endif // CMIC_OUTPUT_RT_H
