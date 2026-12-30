// SPDX-License-Identifier: MIT

#include "CToneOutRT.h"

#include <sched.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

struct ToneOutInputRTState {
    AudioUnit _Nullable unit;
    ToneOutInputRenderFn _Nullable renderFn;
    double sampleRate;
    uint32_t maxFramesPerCallback;
    uint32_t capacityFrames;

    // Preallocated off the audio thread before start:
    float * _Nonnull leftSamples;
    float * _Nonnull rightSamples;
    float * _Nonnull scratchLeft;
    float * _Nonnull scratchRight;
    AudioBufferList * _Nonnull bufferList;

    // Lock-free synchronization between real-time audio thread (single producer)
    // and control thread (consumer after stop + quiescence):
    _Atomic(bool) active;
    _Atomic(uint32_t) inFlight;
    _Atomic(uint64_t) writtenFrames;
    _Atomic(uint64_t) droppedFrames;
    _Atomic(uint64_t) callbackCount;
    _Atomic(OSStatus) lastRenderError;
};

static OSStatus default_audio_unit_render(
    AudioUnit _Nullable unit,
    AudioUnitRenderActionFlags * _Nonnull ioActionFlags,
    const AudioTimeStamp * _Nonnull inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nonnull ioData
) {
    if (unit == NULL) {
        return kAudioUnitErr_InvalidParameter;
    }
    return AudioUnitRender(unit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
}

ToneOutInputRTStateRef _Nullable tone_out_input_rt_create(
    AudioUnit _Nullable unit,
    double sampleRate,
    uint32_t maxFramesPerCallback,
    uint32_t capacityFrames,
    ToneOutInputRenderFn _Nullable renderFn
) {
    if (sampleRate <= 0.0 || maxFramesPerCallback == 0 || capacityFrames == 0) {
        return NULL;
    }

    struct ToneOutInputRTState *state =
        (struct ToneOutInputRTState *)calloc(1, sizeof(struct ToneOutInputRTState));
    if (state == NULL) {
        return NULL;
    }

    float *leftSamples = (float *)calloc((size_t)capacityFrames, sizeof(float));
    float *rightSamples = (float *)calloc((size_t)capacityFrames, sizeof(float));
    float *scratchLeft = (float *)calloc((size_t)maxFramesPerCallback, sizeof(float));
    float *scratchRight = (float *)calloc((size_t)maxFramesPerCallback, sizeof(float));
    size_t ablBytes = offsetof(AudioBufferList, mBuffers) + 2 * sizeof(AudioBuffer);
    AudioBufferList *bufferList = (AudioBufferList *)calloc(1, ablBytes);

    if (leftSamples == NULL || rightSamples == NULL || scratchLeft == NULL ||
        scratchRight == NULL || bufferList == NULL) {
        free(leftSamples);
        free(rightSamples);
        free(scratchLeft);
        free(scratchRight);
        free(bufferList);
        free(state);
        return NULL;
    }

    state->unit = unit;
    state->renderFn = (renderFn != NULL) ? renderFn : default_audio_unit_render;
    state->sampleRate = sampleRate;
    state->maxFramesPerCallback = maxFramesPerCallback;
    state->capacityFrames = capacityFrames;
    state->leftSamples = leftSamples;
    state->rightSamples = rightSamples;
    state->scratchLeft = scratchLeft;
    state->scratchRight = scratchRight;
    state->bufferList = bufferList;

    atomic_init(&state->active, false);
    atomic_init(&state->inFlight, 0);
    atomic_init(&state->writtenFrames, 0);
    atomic_init(&state->droppedFrames, 0);
    atomic_init(&state->callbackCount, 0);
    atomic_init(&state->lastRenderError, noErr);

    return state;
}

void tone_out_input_rt_set_active(ToneOutInputRTStateRef _Nonnull state, bool active) {
    atomic_store_explicit(&state->active, active, memory_order_release);
}

void tone_out_input_rt_wait_quiescent(ToneOutInputRTStateRef _Nonnull state) {
    while (atomic_load_explicit(&state->inFlight, memory_order_acquire) != 0) {
        sched_yield();
    }
}

void tone_out_input_rt_destroy(ToneOutInputRTStateRef _Nullable state) {
    if (state == NULL) {
        return;
    }
    free(state->leftSamples);
    free(state->rightSamples);
    free(state->scratchLeft);
    free(state->scratchRight);
    free(state->bufferList);
    free(state);
}

uint64_t tone_out_input_rt_written_frames(ToneOutInputRTStateRef _Nonnull state) {
    return atomic_load_explicit(&state->writtenFrames, memory_order_acquire);
}

uint64_t tone_out_input_rt_dropped_frames(ToneOutInputRTStateRef _Nonnull state) {
    return atomic_load_explicit(&state->droppedFrames, memory_order_acquire);
}

uint64_t tone_out_input_rt_callback_count(ToneOutInputRTStateRef _Nonnull state) {
    return atomic_load_explicit(&state->callbackCount, memory_order_acquire);
}

OSStatus tone_out_input_rt_last_render_error(ToneOutInputRTStateRef _Nonnull state) {
    return atomic_load_explicit(&state->lastRenderError, memory_order_acquire);
}

double tone_out_input_rt_sample_rate(ToneOutInputRTStateRef _Nonnull state) {
    return state->sampleRate;
}

uint32_t tone_out_input_rt_capacity_frames(ToneOutInputRTStateRef _Nonnull state) {
    return state->capacityFrames;
}

const float * _Nonnull tone_out_input_rt_left_samples(ToneOutInputRTStateRef _Nonnull state) {
    return state->leftSamples;
}

const float * _Nonnull tone_out_input_rt_right_samples(ToneOutInputRTStateRef _Nonnull state) {
    return state->rightSamples;
}

OSStatus tone_out_input_rt_callback(
    void * _Nonnull inRefCon,
    AudioUnitRenderActionFlags * _Nonnull ioActionFlags,
    const AudioTimeStamp * _Nonnull inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList * _Nullable ioData
) {
    (void)ioData;
    struct ToneOutInputRTState *state = (struct ToneOutInputRTState *)inRefCon;

    atomic_fetch_add_explicit(&state->inFlight, 1, memory_order_acq_rel);

    if (!atomic_load_explicit(&state->active, memory_order_acquire)) {
        atomic_fetch_sub_explicit(&state->inFlight, 1, memory_order_release);
        return noErr;
    }

    if (inNumberFrames == 0 || inNumberFrames > state->maxFramesPerCallback) {
        atomic_fetch_sub_explicit(&state->inFlight, 1, memory_order_release);
        return noErr;
    }

    // Use the preallocated 2-channel AudioBufferList and scratch buffers (zero allocations, zero locks).
    AudioBufferList *abl = state->bufferList;
    UInt32 byteCount = inNumberFrames * (UInt32)sizeof(float);
    abl->mNumberBuffers = 2;
    abl->mBuffers[0].mNumberChannels = 1;
    abl->mBuffers[0].mDataByteSize = byteCount;
    abl->mBuffers[0].mData = state->scratchLeft;
    abl->mBuffers[1].mNumberChannels = 1;
    abl->mBuffers[1].mDataByteSize = byteCount;
    abl->mBuffers[1].mData = state->scratchRight;

    OSStatus status = state->renderFn(
        state->unit,
        ioActionFlags,
        inTimeStamp,
        inBusNumber,
        inNumberFrames,
        abl
    );
    if (status != noErr) {
        atomic_store_explicit(&state->lastRenderError, status, memory_order_release);
        atomic_fetch_sub_explicit(&state->inFlight, 1, memory_order_release);
        return status;
    }

    // Re-check active before writing, then publish the new write position atomically (release).
    if (atomic_load_explicit(&state->active, memory_order_acquire)) {
        uint64_t pos = atomic_load_explicit(&state->writtenFrames, memory_order_relaxed);
        uint64_t cap = (uint64_t)state->capacityFrames;
        uint64_t remaining = (pos < cap) ? (cap - pos) : 0;
        uint64_t toCopy = ((uint64_t)inNumberFrames < remaining) ? (uint64_t)inNumberFrames : remaining;

        if (toCopy > 0) {
            memcpy(state->leftSamples + pos, state->scratchLeft, (size_t)toCopy * sizeof(float));
            memcpy(state->rightSamples + pos, state->scratchRight, (size_t)toCopy * sizeof(float));
            atomic_store_explicit(&state->writtenFrames, pos + toCopy, memory_order_release);
        }
        if (toCopy < (uint64_t)inNumberFrames) {
            atomic_fetch_add_explicit(
                &state->droppedFrames,
                (uint64_t)inNumberFrames - toCopy,
                memory_order_relaxed
            );
        }
        atomic_fetch_add_explicit(&state->callbackCount, 1, memory_order_relaxed);
    }

    atomic_fetch_sub_explicit(&state->inFlight, 1, memory_order_release);
    return noErr;
}
