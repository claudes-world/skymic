// SPDX-License-Identifier: MIT

#ifndef CTONE_OUT_RT_H
#define CTONE_OUT_RT_H

#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef OSStatus (*ToneOutInputRenderFn)(
    AudioUnit _Nullable unit,
    AudioUnitRenderActionFlags * _Nonnull ioActionFlags,
    const AudioTimeStamp * _Nonnull inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nonnull ioData
);

typedef struct ToneOutInputRTState *ToneOutInputRTStateRef;

/// Allocates bounded stereo sample storage, scratch buffers, and a preallocated 2-channel
/// `AudioBufferList` off the audio thread before starting the input unit.
/// If `renderFn` is NULL, `AudioUnitRender` is used.
ToneOutInputRTStateRef _Nullable tone_out_input_rt_create(
    AudioUnit _Nullable unit,
    double sampleRate,
    uint32_t maxFramesPerCallback,
    uint32_t capacityFrames,
    ToneOutInputRenderFn _Nullable renderFn
);

/// Enables or disables capture in the real-time callback.
void tone_out_input_rt_set_active(ToneOutInputRTStateRef _Nonnull state, bool active);

/// Spins/yields on the control thread until no audio callback is still executing inside `state`.
void tone_out_input_rt_wait_quiescent(ToneOutInputRTStateRef _Nonnull state);

/// Frees all preallocated storage. Caller MUST stop the unit and call
/// `tone_out_input_rt_wait_quiescent` first.
void tone_out_input_rt_destroy(ToneOutInputRTStateRef _Nullable state);

/// Acquires the atomically published frame count written to `left` and `right` storage.
uint64_t tone_out_input_rt_written_frames(ToneOutInputRTStateRef _Nonnull state);

/// Returns frames dropped after reaching bounded capacity.
uint64_t tone_out_input_rt_dropped_frames(ToneOutInputRTStateRef _Nonnull state);

/// Returns total real-time callbacks processed while active.
uint64_t tone_out_input_rt_callback_count(ToneOutInputRTStateRef _Nonnull state);

/// Returns the last non-zero OSStatus from `AudioUnitRender` (or `noErr`).
OSStatus tone_out_input_rt_last_render_error(ToneOutInputRTStateRef _Nonnull state);

/// Returns the sample rate recorded at creation time.
double tone_out_input_rt_sample_rate(ToneOutInputRTStateRef _Nonnull state);

/// Returns the bounded capacity in frames.
uint32_t tone_out_input_rt_capacity_frames(ToneOutInputRTStateRef _Nonnull state);

/// Direct pointers to preallocated sample storage. Read ONLY after stopping and quiescing.
const float * _Nonnull tone_out_input_rt_left_samples(ToneOutInputRTStateRef _Nonnull state);
const float * _Nonnull tone_out_input_rt_right_samples(ToneOutInputRTStateRef _Nonnull state);

/// Lock-free, allocation-free AUHAL input callback.
OSStatus tone_out_input_rt_callback(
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

#endif // CTONE_OUT_RT_H
