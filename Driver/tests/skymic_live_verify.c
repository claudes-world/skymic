// SPDX-License-Identifier: GPL-3.0-only
// Live Core Audio verification, 10-minute audio soak, and authorized input loopback
// check for the installed SkyMic virtual audio driver (do.claude.skymic_UID).
//
// Results and exit codes:
//   0 = PASS              (all output + authorized 440L/880R input checks passed)
//   1 = FAIL              (any output error, rate error, or authorized input failure)
//   3 = INPUT_NOT_PROVEN  (output checks passed, but macOS denied/withheld microphone permission)
//   2 = usage error
//
// Privacy & safety rules:
// - Never modifies default audio devices or macOS privacy settings.
// - Never opens a physical microphone (strictly binds by UID to do.claude.skymic_UID).
// - Never logs or writes audio samples to disk (records aggregate metrics only).

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern CFStringRef const AVMediaTypeAudio;

enum {
    EXIT_PASS             = 0,
    EXIT_FAIL             = 1,
    EXIT_USAGE            = 2,
    EXIT_INPUT_NOT_PROVEN = 3,
};

// AVAuthorizationStatus values: 0=NotDetermined, 1=Restricted, 2=Denied, 3=Authorized
static long query_mic_auth_status(void) {
    Class cls = objc_getClass("AVCaptureDevice");
    if (!cls) return -1;
    long (*fn)(id, SEL, CFStringRef) = (long (*)(id, SEL, CFStringRef))objc_msgSend;
    return fn((id)cls, sel_registerName("authorizationStatusForMediaType:"), AVMediaTypeAudio);
}

static const char *auth_status_name(long st) {
    switch (st) {
        case 0: return "NotDetermined";
        case 1: return "Restricted";
        case 2: return "Denied";
        case 3: return "Authorized";
        default: return "Unknown";
    }
}

static const char *kSkyMicUID    = "do.claude.skymic_UID";
static const char *kBlackHoleUID = "BlackHole2ch_UID";

static bool get_cfstring(AudioObjectID obj, AudioObjectPropertySelector sel, char *buf, size_t len) {
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    if (!AudioObjectHasProperty(obj, &addr)) return false;
    CFStringRef s = NULL; UInt32 size = sizeof(s);
    if (AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, &s) != noErr || !s) return false;
    bool ok = CFStringGetCString(s, buf, (CFIndex)len, kCFStringEncodingUTF8);
    CFRelease(s);
    return ok;
}

static bool get_u32(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32 *out) {
    AudioObjectPropertyAddress addr = { sel, scope, kAudioObjectPropertyElementMain };
    if (!AudioObjectHasProperty(obj, &addr)) return false;
    UInt32 size = sizeof(*out);
    return AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, out) == noErr;
}

static bool get_f64(AudioObjectID obj, AudioObjectPropertySelector sel, Float64 *out) {
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    if (!AudioObjectHasProperty(obj, &addr)) return false;
    UInt32 size = sizeof(*out);
    return AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, out) == noErr;
}

static int get_channels(AudioObjectID dev, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyStreamConfiguration, scope, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &addr, 0, NULL, &size) != noErr || size == 0) return 0;
    AudioBufferList *abl = (AudioBufferList *)malloc(size);
    if (!abl) return 0;
    int ch = 0;
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, abl) == noErr) {
        for (UInt32 i = 0; i < abl->mNumberBuffers; i++) ch += (int)abl->mBuffers[i].mNumberChannels;
    }
    free(abl);
    return ch;
}

static AudioObjectID find_object_by_uid(AudioObjectPropertySelector listSel, AudioObjectPropertySelector uidSel, const char *target) {
    AudioObjectPropertyAddress addr = { listSel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0)
        return kAudioObjectUnknown;
    UInt32 count = size / sizeof(AudioObjectID);
    AudioObjectID *ids = (AudioObjectID *)calloc(count, sizeof(AudioObjectID));
    if (!ids) return kAudioObjectUnknown;
    AudioObjectID found = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, ids) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            char uid[256] = "";
            if (get_cfstring(ids[i], uidSel, uid, sizeof(uid)) && strcmp(uid, target) == 0) {
                found = ids[i]; break;
            }
        }
    }
    free(ids);
    return found;
}

static AudioObjectID find_device_by_uid(const char *uid) {
    return find_object_by_uid(kAudioHardwarePropertyDevices, kAudioDevicePropertyDeviceUID, uid);
}

static AudioObjectID find_box_by_uid(const char *uid) {
    return find_object_by_uid(kAudioHardwarePropertyBoxList, kAudioBoxPropertyBoxUID, uid);
}

static void print_default(const char *label, AudioObjectPropertySelector sel) {
    AudioObjectID dev = kAudioObjectUnknown; UInt32 size = sizeof(dev);
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    char uid[256] = "(none)";
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &dev) == noErr && dev != kAudioObjectUnknown)
        (void)get_cfstring(dev, kAudioDevicePropertyDeviceUID, uid, sizeof(uid));
    printf("DEFAULT_%s=%u:%s\n", label, (unsigned)dev, uid);
}

static int cmd_defaults(void) {
    print_default("INPUT", kAudioHardwarePropertyDefaultInputDevice);
    print_default("OUTPUT", kAudioHardwarePropertyDefaultOutputDevice);
    print_default("SYSTEM", kAudioHardwarePropertyDefaultSystemOutputDevice);
    return 0;
}

static int cmd_inspect(void) {
    cmd_defaults();
    AudioObjectID bh = find_device_by_uid(kBlackHoleUID);
    if (bh != kAudioObjectUnknown) {
        UInt32 alive = 0; Float64 rate = 0;
        (void)get_u32(bh, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, &alive);
        (void)get_f64(bh, kAudioDevicePropertyNominalSampleRate, &rate);
        printf("BLACKHOLE=present id=%u alive=%u in=%d out=%d rate=%.0f\n",
               (unsigned)bh, (unsigned)alive,
               get_channels(bh, kAudioObjectPropertyScopeInput),
               get_channels(bh, kAudioObjectPropertyScopeOutput), rate);
    } else {
        printf("BLACKHOLE=absent\n");
    }

    AudioObjectID dev = find_device_by_uid(kSkyMicUID);
    if (dev == kAudioObjectUnknown) { printf("SKYMIC=absent\n"); return 1; }

    char name[256] = "", mfr[256] = "", modelUID[256] = "";
    UInt32 alive = 0, latOut = 0, safeOut = 0; Float64 rate = 0;
    (void)get_cfstring(dev, kAudioObjectPropertyName, name, sizeof(name));
    (void)get_cfstring(dev, kAudioObjectPropertyManufacturer, mfr, sizeof(mfr));
    (void)get_cfstring(dev, kAudioDevicePropertyModelUID, modelUID, sizeof(modelUID));
    (void)get_u32(dev, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, &alive);
    (void)get_u32(dev, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, &latOut);
    (void)get_u32(dev, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, &safeOut);
    (void)get_f64(dev, kAudioDevicePropertyNominalSampleRate, &rate);
    int inCh = get_channels(dev, kAudioObjectPropertyScopeInput);
    int outCh = get_channels(dev, kAudioObjectPropertyScopeOutput);
    printf("SKYMIC=present id=%u alive=%u name=\"%s\" mfr=\"%s\" modelUID=\"%s\" in=%d out=%d rate=%.0f lat=%u safe=%u\n",
           (unsigned)dev, (unsigned)alive, name, mfr, modelUID, inCh, outCh, rate, (unsigned)latOut, (unsigned)safeOut);

    AudioObjectID box = find_box_by_uid(kSkyMicUID);
    if (box == kAudioObjectUnknown) {
        fprintf(stderr, "ERROR: SkyMic Box (%s) not found\n", kSkyMicUID);
        return 1;
    }
    char bName[256] = "", bModel[256] = "", bMfr[256] = "", bSerial[256] = "", bFw[256] = "";
    (void)get_cfstring(box, kAudioObjectPropertyName, bName, sizeof(bName));
    (void)get_cfstring(box, kAudioObjectPropertyModelName, bModel, sizeof(bModel));
    (void)get_cfstring(box, kAudioObjectPropertyManufacturer, bMfr, sizeof(bMfr));
    (void)get_cfstring(box, kAudioObjectPropertySerialNumber, bSerial, sizeof(bSerial));
    (void)get_cfstring(box, kAudioObjectPropertyFirmwareVersion, bFw, sizeof(bFw));
    printf("SKYMIC_BOX=id=%u name=\"%s\" model=\"%s\" mfr=\"%s\" serial=\"%s\" fw=\"%s\"\n",
           (unsigned)box, bName, bModel, bMfr, bSerial, bFw);

    if (alive != 1 || inCh < 2 || outCh < 2 ||
        strcmp(name, "SkyMic") != 0 || strcmp(mfr, "SkyMic") != 0 ||
        strcmp(bName, "SkyMic") != 0 || strcmp(bModel, "SkyMic") != 0 ||
        strcmp(bMfr, "SkyMic") != 0 || strncmp(bSerial, "SkyMic-", 7) != 0) {
        fprintf(stderr, "ERROR: SkyMic device/box branding check failed!\n");
        return 1;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Live AUHAL output + strictly verified 440 Hz Left / 880 Hz Right input check
// ---------------------------------------------------------------------------
typedef struct {
    double phaseL, phaseR, clientRate, inputRate;
    struct mach_timebase_info tb;
    uint64_t lastOutCbNs, lastInCbNs;
    _Atomic uint64_t segSettleUntilNs;
    _Atomic uint64_t outCallbacks, outTotalFrames, outSegCallbacks, outSegFrames;
    _Atomic uint64_t outMaxGapUs, outSegMaxGapUs, outRenderErrors;
    _Atomic uint32_t outPeakBitsL, outPeakBitsR;

    AudioUnit inputUnit;
    Float32 *inScratch;
    UInt32 inScratchCap;
    _Atomic uint64_t inCallbacks, inTotalFrames, inSegCallbacks, inSegFrames;
    _Atomic uint64_t inMaxGapUs, inSegMaxGapUs, inRenderErrors;
    _Atomic uint64_t inWindowsDone, inWindowsPassed;
    _Atomic uint32_t inRmsBitsL, inRmsBitsR;
    _Atomic uint32_t inRatioL440Bits, inRatioL880Bits, inRatioR440Bits, inRatioR880Bits;
    _Atomic uint64_t rateChangeEvents;

    // Input-callback-only DFT accumulators (0.25 s window: exact integer bins 110 & 220 at 44.1/48/96 kHz!)
    UInt32 dftN, dftPos;
    double dftSumSqL, dftSumSqR;
    double reL440, imL440, reL880, imL880;
    double reR440, imR440, reR880, imR880;
} AudioSoakState;

static inline uint32_t f32_bits(float v) { uint32_t b; memcpy(&b, &v, sizeof(b)); return b; }
static inline float bits_f32(uint32_t b) { float v; memcpy(&v, &b, sizeof(b)); return v; }
static uint64_t now_ns(const struct mach_timebase_info *tb) { return (mach_absolute_time() * tb->numer) / tb->denom; }
static float lin_to_dbfs(float v) { return (v > 1e-7f) ? (20.0f * log10f(v)) : -140.0f; }

static void update_max_u64(_Atomic uint64_t *slot, uint64_t val) {
    uint64_t prev = atomic_load_explicit(slot, memory_order_relaxed);
    while (val > prev && !atomic_compare_exchange_weak_explicit(slot, &prev, val, memory_order_relaxed, memory_order_relaxed)) {}
}

static void reset_dft(AudioSoakState *s) {
    s->dftPos = 0;
    s->dftSumSqL = s->dftSumSqR = 0.0;
    s->reL440 = s->imL440 = s->reL880 = s->imL880 = 0.0;
    s->reR440 = s->imR440 = s->reR880 = s->imR880 = 0.0;
}

static OSStatus output_render_cb(void *inRefCon, AudioUnitRenderActionFlags *ioFlags,
                                 const AudioTimeStamp *ts, UInt32 bus, UInt32 nFrames, AudioBufferList *ioData) {
    (void)ioFlags; (void)ts; (void)bus;
    AudioSoakState *s = (AudioSoakState *)inRefCon;
    uint64_t t = now_ns(&s->tb);
    uint64_t settle = atomic_load_explicit(&s->segSettleUntilNs, memory_order_relaxed);
    if (s->lastOutCbNs != 0 && t > s->lastOutCbNs && t >= settle) {
        uint64_t gapUs = (t - s->lastOutCbNs) / 1000;
        update_max_u64(&s->outMaxGapUs, gapUs);
        update_max_u64(&s->outSegMaxGapUs, gapUs);
    }
    s->lastOutCbNs = t;

    if (!ioData || ioData->mNumberBuffers < 1 || !ioData->mBuffers[0].mData) {
        atomic_fetch_add_explicit(&s->outRenderErrors, 1, memory_order_relaxed);
        return noErr;
    }
    Float32 *out = (Float32 *)ioData->mBuffers[0].mData;
    const double incL = 2.0 * M_PI * 440.0 / s->clientRate;
    const double incR = 2.0 * M_PI * 880.0 / s->clientRate;
    float peakL = 0.0f, peakR = 0.0f;
    for (UInt32 i = 0; i < nFrames; i++) {
        float l = 0.25f * (float)sin(s->phaseL);
        float r = 0.25f * (float)sin(s->phaseR);
        out[i * 2 + 0] = l;
        out[i * 2 + 1] = r;
        if (fabsf(l) > peakL) peakL = fabsf(l);
        if (fabsf(r) > peakR) peakR = fabsf(r);
        s->phaseL += incL; if (s->phaseL >= 2.0 * M_PI) s->phaseL -= 2.0 * M_PI;
        s->phaseR += incR; if (s->phaseR >= 2.0 * M_PI) s->phaseR -= 2.0 * M_PI;
    }
    atomic_store_explicit(&s->outPeakBitsL, f32_bits(peakL), memory_order_relaxed);
    atomic_store_explicit(&s->outPeakBitsR, f32_bits(peakR), memory_order_relaxed);
    atomic_fetch_add_explicit(&s->outCallbacks, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->outTotalFrames, nFrames, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->outSegCallbacks, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->outSegFrames, nFrames, memory_order_relaxed);
    return noErr;
}

static OSStatus input_render_cb(void *inRefCon, AudioUnitRenderActionFlags *ioFlags,
                                const AudioTimeStamp *ts, UInt32 bus, UInt32 nFrames, AudioBufferList *ioData) {
    (void)ioData;
    AudioSoakState *s = (AudioSoakState *)inRefCon;
    uint64_t t = now_ns(&s->tb);
    uint64_t settle = atomic_load_explicit(&s->segSettleUntilNs, memory_order_relaxed);
    if (s->lastInCbNs != 0 && t > s->lastInCbNs && t >= settle) {
        uint64_t gapUs = (t - s->lastInCbNs) / 1000;
        update_max_u64(&s->inMaxGapUs, gapUs);
        update_max_u64(&s->inSegMaxGapUs, gapUs);
    }
    s->lastInCbNs = t;

    if (!s->inputUnit || nFrames == 0 || nFrames > s->inScratchCap) {
        atomic_fetch_add_explicit(&s->inRenderErrors, 1, memory_order_relaxed);
        return noErr;
    }
    AudioBufferList abl;
    abl.mNumberBuffers = 1;
    abl.mBuffers[0].mNumberChannels = 2;
    abl.mBuffers[0].mDataByteSize = nFrames * 2 * sizeof(Float32);
    abl.mBuffers[0].mData = s->inScratch;
    OSStatus st = AudioUnitRender(s->inputUnit, ioFlags, ts, bus, nFrames, &abl);
    if (st != noErr) {
        atomic_fetch_add_explicit(&s->inRenderErrors, 1, memory_order_relaxed);
        return noErr;
    }
    atomic_fetch_add_explicit(&s->inCallbacks, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->inTotalFrames, nFrames, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->inSegCallbacks, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&s->inSegFrames, nFrames, memory_order_relaxed);

    if (t < settle || s->dftN == 0) {
        reset_dft(s);
        return noErr;
    }

    const double w440 = 2.0 * M_PI * 440.0 / s->inputRate;
    const double w880 = 2.0 * M_PI * 880.0 / s->inputRate;
    for (UInt32 i = 0; i < nFrames; i++) {
        double l = s->inScratch[i * 2 + 0];
        double r = s->inScratch[i * 2 + 1];
        double a440 = w440 * (double)s->dftPos;
        double a880 = w880 * (double)s->dftPos;
        double c4 = cos(a440), s4 = sin(a440), c8 = cos(a880), s8 = sin(a880);
        s->dftSumSqL += l * l; s->dftSumSqR += r * r;
        s->reL440 += l * c4; s->imL440 += l * s4;
        s->reL880 += l * c8; s->imL880 += l * s8;
        s->reR440 += r * c4; s->imR440 += r * s4;
        s->reR880 += r * c8; s->imR880 += r * s8;
        if (++s->dftPos >= s->dftN) {
            // Single-bin power fraction for real signal: 2*(re^2+im^2) / (N * sumSq)
            double N = (double)s->dftN;
            float rmsL = (float)sqrt(s->dftSumSqL / N);
            float rmsR = (float)sqrt(s->dftSumSqR / N);
            float rL4 = (s->dftSumSqL > 1e-12) ? (float)(2.0 * (s->reL440*s->reL440 + s->imL440*s->imL440) / (N * s->dftSumSqL)) : 0.0f;
            float rL8 = (s->dftSumSqL > 1e-12) ? (float)(2.0 * (s->reL880*s->reL880 + s->imL880*s->imL880) / (N * s->dftSumSqL)) : 0.0f;
            float rR4 = (s->dftSumSqR > 1e-12) ? (float)(2.0 * (s->reR440*s->reR440 + s->imR440*s->imR440) / (N * s->dftSumSqR)) : 0.0f;
            float rR8 = (s->dftSumSqR > 1e-12) ? (float)(2.0 * (s->reR880*s->reR880 + s->imR880*s->imR880) / (N * s->dftSumSqR)) : 0.0f;
            atomic_store_explicit(&s->inRmsBitsL, f32_bits(rmsL), memory_order_relaxed);
            atomic_store_explicit(&s->inRmsBitsR, f32_bits(rmsR), memory_order_relaxed);
            atomic_store_explicit(&s->inRatioL440Bits, f32_bits(rL4), memory_order_relaxed);
            atomic_store_explicit(&s->inRatioL880Bits, f32_bits(rL8), memory_order_relaxed);
            atomic_store_explicit(&s->inRatioR440Bits, f32_bits(rR4), memory_order_relaxed);
            atomic_store_explicit(&s->inRatioR880Bits, f32_bits(rR8), memory_order_relaxed);
            atomic_fetch_add_explicit(&s->inWindowsDone, 1, memory_order_relaxed);
            if (rmsL >= 0.05f && rmsR >= 0.05f && rL4 >= 0.70f && rL8 <= 0.05f && rR8 >= 0.70f && rR4 <= 0.05f) {
                atomic_fetch_add_explicit(&s->inWindowsPassed, 1, memory_order_relaxed);
            }
            reset_dft(s);
        }
    }
    return noErr;
}

static AudioUnit open_output(AudioObjectID dev, AudioSoakState *state) {
    AudioComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0 };
    AudioComponent c = AudioComponentFindNext(NULL, &d);
    AudioUnit au = NULL;
    if (!c || AudioComponentInstanceNew(c, &au) != noErr || !au) return NULL;
    UInt32 zero = 0, one = 1, maxF = 4096;
    AudioStreamBasicDescription fmt = { state->clientRate, kAudioFormatLinearPCM,
        kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 8, 1, 8, 2, 32, 0 };
    AURenderCallbackStruct cb = { output_render_cb, state };
    state->lastOutCbNs = 0;
    if (AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &zero, sizeof(zero)) != noErr ||
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, sizeof(one)) != noErr ||
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, sizeof(dev)) != noErr ||
        AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxF, sizeof(maxF)) != noErr ||
        AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof(fmt)) != noErr ||
        AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb)) != noErr ||
        AudioUnitInitialize(au) != noErr || AudioOutputUnitStart(au) != noErr) {
        AudioUnitUninitialize(au); AudioComponentInstanceDispose(au); return NULL;
    }
    return au;
}

static AudioUnit open_input(AudioObjectID dev, AudioSoakState *state) {
    AudioComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0 };
    AudioComponent c = AudioComponentFindNext(NULL, &d);
    AudioUnit au = NULL;
    if (!c || AudioComponentInstanceNew(c, &au) != noErr || !au) return NULL;
    Float64 devRate = 48000.0;
    (void)get_f64(dev, kAudioDevicePropertyNominalSampleRate, &devRate);
    state->inputRate = devRate;
    state->dftN = (UInt32)llround(devRate * 0.25); // exact 0.25 s window
    reset_dft(state);
    state->lastInCbNs = 0;

    UInt32 zero = 0, one = 1, maxF = 4096;
    AudioStreamBasicDescription fmt = { devRate, kAudioFormatLinearPCM,
        kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 8, 1, 8, 2, 32, 0 };
    state->inputUnit = au;
    AURenderCallbackStruct cb = { input_render_cb, state };
    if (AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, sizeof(one)) != noErr ||
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, sizeof(zero)) != noErr ||
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, sizeof(dev)) != noErr ||
        AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxF, sizeof(maxF)) != noErr ||
        AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, sizeof(fmt)) != noErr ||
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, sizeof(cb)) != noErr ||
        AudioUnitInitialize(au) != noErr || AudioOutputUnitStart(au) != noErr) {
        state->inputUnit = NULL; AudioUnitUninitialize(au); AudioComponentInstanceDispose(au); return NULL;
    }
    return au;
}

static void close_unit(AudioUnit *au) {
    if (*au) { AudioOutputUnitStop(*au); AudioUnitUninitialize(*au); AudioComponentInstanceDispose(*au); *au = NULL; }
}

static bool set_rate(AudioObjectID dev, Float64 target) {
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    if (AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(target), &target) != noErr) return false;
    for (int i = 0; i < 40; i++) {
        Float64 cur = 0.0;
        if (get_f64(dev, kAudioDevicePropertyNominalSampleRate, &cur) && fabs(cur - target) < 1.0) return true;
        usleep(100000);
    }
    return false;
}

// allow_interactive_input=false (--soak-live): NEVER opens input if micAuth != Authorized (guarantees 0 prompts in headless runs).
// allow_interactive_input=true  (--check-input): opens input when Authorized or NotDetermined (for owner's one-click check).
static int run_verify(int totalSec, bool allow_interactive_input) {
    if (totalSec < 12) totalSec = 12;
    AudioObjectID dev = find_device_by_uid(kSkyMicUID);
    if (dev == kAudioObjectUnknown) {
        fprintf(stderr, "ERROR: SkyMic device (%s) not found\nRESULT=FAIL\n", kSkyMicUID);
        return EXIT_FAIL;
    }

    long auth = query_mic_auth_status();
    bool try_input = (auth == 3) || (allow_interactive_input && auth == 0);
    printf("[verify] SkyMic id=%u totalSec=%d micAuth=%s(%ld) tryInput=%s\n",
           (unsigned)dev, totalSec, auth_status_name(auth), auth, try_input ? "yes" : "no");
    fflush(stdout);

    if (allow_interactive_input && !try_input) {
        printf("[verify] macOS microphone permission is %s — cannot verify microphone input without permission.\n", auth_status_name(auth));
        printf("RESULT=INPUT_NOT_PROVEN\n");
        return EXIT_INPUT_NOT_PROVEN;
    }

    AudioSoakState state;
    memset(&state, 0, sizeof(state));
    state.clientRate = 48000.0;
    mach_timebase_info(&state.tb);
    state.inScratchCap = 8192;
    state.inScratch = (Float32 *)calloc(state.inScratchCap * 2, sizeof(Float32));
    if (!set_rate(dev, 48000.0)) {
        fprintf(stderr, "ERROR: Failed to set 48000 Hz on SkyMic\nRESULT=FAIL\n");
        free(state.inScratch);
        return EXIT_FAIL;
    }

    AudioObjectPropertyAddress rateAddr = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    dispatch_queue_t lq = dispatch_queue_create("do.claude.skymic.verify.listener", DISPATCH_QUEUE_SERIAL);
    AudioSoakState *sp = &state;
    AudioObjectPropertyListenerBlock rateBlk = ^(UInt32 n, const AudioObjectPropertyAddress *a) {
        (void)n; (void)a; atomic_fetch_add_explicit(&sp->rateChangeEvents, 1, memory_order_relaxed);
    };
    (void)AudioObjectAddPropertyListenerBlock(dev, &rateAddr, lq, rateBlk);

    AudioUnit outAU = open_output(dev, &state);
    if (!outAU) {
        fprintf(stderr, "ERROR: Failed to start AUHAL output on SkyMic\nRESULT=FAIL\n");
        (void)AudioObjectRemovePropertyListenerBlock(dev, &rateAddr, lq, rateBlk);
        dispatch_release(lq); free(state.inScratch);
        return EXIT_FAIL;
    }

    AudioUnit inAU = try_input ? open_input(dev, &state) : NULL;
    bool input_authorized = (auth == 3);
    if (allow_interactive_input && auth == 0) {
        // After starting input in interactive Terminal, re-check read-only auth status (never modifies settings).
        usleep(500000);
        auth = query_mic_auth_status();
        input_authorized = (auth == 3);
        if (!input_authorized) {
            close_unit(&inAU); state.inputUnit = NULL;
        }
    }

    const Float64 rates[4] = { 48000.0, 44100.0, 96000.0, 48000.0 };
    int segDur = totalSec / 4, rem = totalSec - segDur * 4;
    int outFails = 0, inFails = 0, liveSwitches = 0;
    const uint64_t kMaxGapUs = 250000; // 250 ms bounded callback gap limit
    uint64_t runStartNs = now_ns(&state.tb);

    for (int seg = 0; seg < 4; seg++) {
        int dur = segDur + (seg == 3 ? rem : 0);
        Float64 targetRate = rates[seg];
        if (seg > 0) {
            printf("[verify] LIVE rate change -> %.0f Hz...\n", targetRate);
            fflush(stdout);
            if (!set_rate(dev, targetRate)) { outFails++; break; }
            close_unit(&outAU); close_unit(&inAU); state.inputUnit = NULL;
            outAU = open_output(dev, &state);
            if (!outAU) { outFails++; break; }
            if (input_authorized) {
                inAU = open_input(dev, &state);
                if (!inAU) inFails++;
            }
            liveSwitches++;
        }

        atomic_store(&state.outSegCallbacks, 0); atomic_store(&state.outSegFrames, 0); atomic_store(&state.outSegMaxGapUs, 0);
        atomic_store(&state.inSegCallbacks, 0); atomic_store(&state.inSegFrames, 0); atomic_store(&state.inSegMaxGapUs, 0);
        atomic_store(&state.inWindowsDone, 0); atomic_store(&state.inWindowsPassed, 0);
        uint64_t segStartNs = now_ns(&state.tb);
        atomic_store(&state.segSettleUntilNs, segStartNs + 600000000ULL); // 600 ms settle after open/switch

        for (int elapsed = 0; elapsed < dur; ) {
            int step = (dur - elapsed >= 30) ? 30 : (dur - elapsed);
            sleep((unsigned)step);
            elapsed += step;
            Float64 curRate = 0.0; (void)get_f64(dev, kAudioDevicePropertyNominalSampleRate, &curRate);
            double totS = (double)(now_ns(&state.tb) - runStartNs) / 1e9;
            double segS = (double)(now_ns(&state.tb) - segStartNs) / 1e9;
            double eff = (segS > 0.1) ? ((double)atomic_load(&state.outSegFrames) / segS) : 0.0;
            printf("[verify] t=%.1fs seg=%d rate=%.0fHz outCb=%llu eff=%.1fHz outGap=%.1fms outErr=%llu inCb=%llu inGap=%.1fms inErr=%llu inWin=%llu/%llu L440=%.2f R880=%.2f inRms=%.1f/%.1fdBFS\n",
                   totS, seg, curRate,
                   (unsigned long long)atomic_load(&state.outCallbacks), eff,
                   (double)atomic_load(&state.outSegMaxGapUs) / 1000.0,
                   (unsigned long long)atomic_load(&state.outRenderErrors),
                   (unsigned long long)atomic_load(&state.inSegCallbacks),
                   (double)atomic_load(&state.inSegMaxGapUs) / 1000.0,
                   (unsigned long long)atomic_load(&state.inRenderErrors),
                   (unsigned long long)atomic_load(&state.inWindowsPassed),
                   (unsigned long long)atomic_load(&state.inWindowsDone),
                   bits_f32(atomic_load(&state.inRatioL440Bits)),
                   bits_f32(atomic_load(&state.inRatioR880Bits)),
                   lin_to_dbfs(bits_f32(atomic_load(&state.inRmsBitsL))),
                   lin_to_dbfs(bits_f32(atomic_load(&state.inRmsBitsR))));
            fflush(stdout);
        }

        double segS = (double)(now_ns(&state.tb) - segStartNs) / 1e9;
        Float64 curRate = 0.0; (void)get_f64(dev, kAudioDevicePropertyNominalSampleRate, &curRate);
        double eff = (segS > 0.1) ? ((double)atomic_load(&state.outSegFrames) / segS) : 0.0;
        uint64_t oCb = atomic_load(&state.outSegCallbacks), oGap = atomic_load(&state.outSegMaxGapUs);
        if (fabs(curRate - targetRate) > 1.0 || oCb == 0 || eff < 46000.0 || eff > 50000.0 || oGap > kMaxGapUs) {
            fprintf(stderr, "FAIL [seg %d output]: rate=%.0f/%.0f oCb=%llu eff=%.1f oGap=%.1fms\n",
                    seg, curRate, targetRate, (unsigned long long)oCb, eff, (double)oGap / 1000.0);
            outFails++;
        }
        if (input_authorized) {
            uint64_t iCb = atomic_load(&state.inSegCallbacks), iGap = atomic_load(&state.inSegMaxGapUs);
            uint64_t wDone = atomic_load(&state.inWindowsDone), wPass = atomic_load(&state.inWindowsPassed);
            if (!inAU || iCb == 0 || wDone == 0 || wPass < wDone || iGap > kMaxGapUs) {
                fprintf(stderr, "FAIL [seg %d input]: inAU=%d iCb=%llu win=%llu/%llu iGap=%.1fms L440=%.2f L880=%.2f R440=%.2f R880=%.2f\n",
                        seg, inAU != NULL, (unsigned long long)iCb, (unsigned long long)wPass, (unsigned long long)wDone,
                        (double)iGap / 1000.0,
                        bits_f32(atomic_load(&state.inRatioL440Bits)), bits_f32(atomic_load(&state.inRatioL880Bits)),
                        bits_f32(atomic_load(&state.inRatioR440Bits)), bits_f32(atomic_load(&state.inRatioR880Bits)));
                inFails++;
            }
        }
    }

    close_unit(&outAU); close_unit(&inAU);
    (void)AudioObjectRemovePropertyListenerBlock(dev, &rateAddr, lq, rateBlk);
    dispatch_release(lq); state.inputUnit = NULL; free(state.inScratch);
    (void)set_rate(dev, 48000.0);

    uint64_t outErr = atomic_load(&state.outRenderErrors), inErr = atomic_load(&state.inRenderErrors);
    uint64_t rateEvents = atomic_load(&state.rateChangeEvents);
    printf("[verify] SUMMARY: elapsed=%.1fs switches=%d rateEvents=%llu outErr=%llu outMaxGap=%.1fms inAuth=%s inCb=%llu inErr=%llu inMaxGap=%.1fms\n",
           (double)(now_ns(&state.tb) - runStartNs) / 1e9, liveSwitches,
           (unsigned long long)rateEvents, (unsigned long long)outErr,
           (double)atomic_load(&state.outMaxGapUs) / 1000.0,
           auth_status_name(auth), (unsigned long long)atomic_load(&state.inCallbacks),
           (unsigned long long)inErr, (double)atomic_load(&state.inMaxGapUs) / 1000.0);

    if (outFails != 0 || outErr != 0 || liveSwitches != 3 || rateEvents < 3) {
        printf("RESULT=FAIL\n");
        return EXIT_FAIL;
    }
    if (!input_authorized) {
        printf("RESULT=INPUT_NOT_PROVEN\n");
        return EXIT_INPUT_NOT_PROVEN;
    }
    if (inFails != 0 || inErr != 0 || atomic_load(&state.inCallbacks) == 0) {
        printf("RESULT=FAIL\n");
        return EXIT_FAIL;
    }
    printf("RESULT=PASS\n");
    return EXIT_PASS;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <--defaults|--inspect|--soak-live <sec>|--check-input [sec]>\n", argv[0]);
        return EXIT_USAGE;
    }
    if (strcmp(argv[1], "--defaults") == 0) return cmd_defaults();
    if (strcmp(argv[1], "--inspect") == 0) return cmd_inspect();
    if (strcmp(argv[1], "--soak-live") == 0) return run_verify(argc >= 3 ? atoi(argv[2]) : 600, false);
    if (strcmp(argv[1], "--check-input") == 0) return run_verify(argc >= 3 ? atoi(argv[2]) : 16, true);
    fprintf(stderr, "Unknown option: %s\n", argv[1]);
    return EXIT_USAGE;
}
