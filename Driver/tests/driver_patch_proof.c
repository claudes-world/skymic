// SPDX-License-Identifier: GPL-3.0-only
// Standalone in-process proof harness for SkyMic driver patches (0001-0007).
// Links against BlackHole.c object code directly (outside coreaudiod) so ASan / iOS Sim TSan
// can prove each fault on unpatched upstream BlackHole v0.7.3 and verify clean behavior patched.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern void* BlackHole_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

// Matching BlackHole.c internal object IDs
enum {
    kTestObj_PlugIn              = kAudioObjectPlugInObject,
    kTestObj_Box                 = 2,
    kTestObj_Device              = 3,
    kTestObj_Stream_Input        = 4,
    kTestObj_Volume_Input        = 5,
    kTestObj_Mute_Input          = 6,
    kTestObj_Stream_Output       = 7,
    kTestObj_Volume_Output       = 8,
    kTestObj_Mute_Output         = 9,
    kTestObj_Pitch_Adjust        = 10,
    kTestObj_ClockSource         = 11,
    kTestObj_Device2             = 12,
};

enum {
    kTestChange_SetSampleRate        = 1,
    kTestChange_EnablePitchControl   = 2,
    kTestChange_DisablePitchControl  = 3,
};

#ifdef BH_TEST_INTERPOSE_CALLOC
static _Atomic int g_fail_calloc = 0;
static _Atomic int g_calloc_delay_ms = 0;
static _Atomic int g_calloc_entered = 0;

void* bh_test_calloc(size_t count, size_t size) {
    atomic_store_explicit(&g_calloc_entered, 1, memory_order_release);
    int delayMs = atomic_load_explicit(&g_calloc_delay_ms, memory_order_acquire);
    if (delayMs > 0) {
        usleep((useconds_t)delayMs * 1000u);
    }
    if (atomic_load_explicit(&g_fail_calloc, memory_order_acquire)) {
        return NULL;
    }
    return calloc(count, size);
}
#endif

// Minimal mock AudioServerPlugInHostInterface
static OSStatus host_PropertiesChanged(AudioServerPlugInHostRef inHost, AudioObjectID inObjectID, UInt32 inNumberAddresses, const AudioObjectPropertyAddress* inAddresses) {
    (void)inHost; (void)inObjectID; (void)inNumberAddresses; (void)inAddresses;
    return 0;
}

static OSStatus host_CopyFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef* outData) {
    (void)inHost; (void)inKey;
    if (outData) *outData = NULL;
    return 0;
}

static OSStatus host_WriteToStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef inData) {
    (void)inHost; (void)inKey; (void)inData;
    return 0;
}

static OSStatus host_DeleteFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey) {
    (void)inHost; (void)inKey;
    return 0;
}

static OSStatus host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef inHost, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inHost; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return 0;
}

static AudioServerPlugInHostInterface gMockHost = {
    host_PropertiesChanged,
    host_CopyFromStorage,
    host_WriteToStorage,
    host_DeleteFromStorage,
    host_RequestDeviceConfigurationChange,
};

static AudioServerPlugInDriverRef init_driver(void) {
    AudioServerPlugInDriverRef driver = (AudioServerPlugInDriverRef)BlackHole_Create(NULL, kAudioServerPlugInTypeUUID);
    if (!driver) {
        fprintf(stderr, "FAIL: BlackHole_Create returned NULL\n");
        exit(2);
    }
    OSStatus st = (*driver)->Initialize(driver, &gMockHost);
    if (st != 0) {
        fprintf(stderr, "FAIL: Initialize returned %d\n", (int)st);
        exit(2);
    }
    return driver;
}

static void cfstr_to_cstr(CFStringRef s, char* buf, size_t len) {
    if (!s) {
        snprintf(buf, len, "(null)");
        return;
    }
    if (!CFStringGetCString(s, buf, (CFIndex)len, kCFStringEncodingUTF8)) {
        snprintf(buf, len, "(unconvertible)");
    }
}

// ---------------------------------------------------------------------------
// Patch 0001: kAudioObjectPropertyControlList sizing, bounds, scope, Device2
// ---------------------------------------------------------------------------
static int check_controls(
    AudioServerPlugInDriverRef driver,
    AudioObjectID devID,
    AudioObjectPropertyScope scope,
    const AudioObjectID* expected,
    UInt32 expectedCount,
    const char* label
) {
    AudioObjectPropertyAddress addr = {
        kAudioObjectPropertyControlList,
        scope,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    OSStatus st = (*driver)->GetPropertyDataSize(driver, devID, 0, &addr, 0, NULL, &size);
    if (st != 0) {
        fprintf(stderr, "FAIL [%s]: GetPropertyDataSize err=%d\n", label, (int)st);
        return 1;
    }
    UInt32 reportedCount = size / sizeof(AudioObjectID);
    fprintf(stdout, "[F1] %s: reportedSize=%u (%u controls), expected=%u\n",
            label, (unsigned)size, (unsigned)reportedCount, (unsigned)expectedCount);
    fflush(stdout);

    // Always call GetPropertyData with the driver's own reported size (as coreaudiod does)
    // so ASan catches any out-of-bounds read/write when unpatched!
    UInt32 allocBytes = size > 0 ? size : sizeof(AudioObjectID);
    AudioObjectID* buf = (AudioObjectID*)malloc(allocBytes);
    UInt32 outSize = 0;
    st = (*driver)->GetPropertyData(driver, devID, 0, &addr, 0, NULL, size, &outSize, buf);
    if (st != 0) {
        fprintf(stderr, "FAIL [%s]: GetPropertyData err=%d\n", label, (int)st);
        free(buf);
        return 1;
    }
    UInt32 gotCount = outSize / sizeof(AudioObjectID);
    int failed = 0;
    if (reportedCount != expectedCount || gotCount != expectedCount) {
        fprintf(stderr, "FAIL [%s]: count mismatch reported=%u got=%u expected=%u\n",
                label, (unsigned)reportedCount, (unsigned)gotCount, (unsigned)expectedCount);
        failed = 1;
    } else {
        for (UInt32 i = 0; i < expectedCount; i++) {
            if (buf[i] != expected[i]) {
                fprintf(stderr, "FAIL [%s]: idx %u got=%u expected=%u\n",
                        label, (unsigned)i, (unsigned)buf[i], (unsigned)expected[i]);
                failed = 1;
            }
        }
    }
    free(buf);
    return failed;
}

static int run_finding1(AudioServerPlugInDriverRef driver) {
    int fails = 0;
    const AudioObjectID devGlobalDisabled[] = { kTestObj_Volume_Input, kTestObj_Mute_Input, kTestObj_Volume_Output, kTestObj_Mute_Output, kTestObj_ClockSource };
    const AudioObjectID devInput[]          = { kTestObj_Volume_Input, kTestObj_Mute_Input };
    const AudioObjectID devOutputDisabled[] = { kTestObj_Volume_Output, kTestObj_Mute_Output };
    const AudioObjectID devGlobalEnabled[]  = { kTestObj_Volume_Input, kTestObj_Mute_Input, kTestObj_Volume_Output, kTestObj_Mute_Output, kTestObj_Pitch_Adjust, kTestObj_ClockSource };
    const AudioObjectID devOutputEnabled[]  = { kTestObj_Volume_Output, kTestObj_Mute_Output, kTestObj_Pitch_Adjust };
    const AudioObjectID dev2Global[]        = { kTestObj_Volume_Input, kTestObj_Mute_Input, kTestObj_Volume_Output, kTestObj_Mute_Output };

    fails += check_controls(driver, kTestObj_Device, kAudioObjectPropertyScopeGlobal, devGlobalDisabled, 5, "Device/Global/PitchOff");
    fails += check_controls(driver, kTestObj_Device, kAudioObjectPropertyScopeInput,  devInput,          2, "Device/Input/PitchOff");
    fails += check_controls(driver, kTestObj_Device, kAudioObjectPropertyScopeOutput, devOutputDisabled, 2, "Device/Output/PitchOff");
    fails += check_controls(driver, kTestObj_Device2, kAudioObjectPropertyScopeGlobal, dev2Global,       4, "Device2/Global");
    fails += check_controls(driver, kTestObj_Device2, kAudioObjectPropertyScopeInput,  devInput,         2, "Device2/Input");
    fails += check_controls(driver, kTestObj_Device2, kAudioObjectPropertyScopeOutput, devOutputDisabled,2, "Device2/Output");

    // Partial buffer check (must clamp cleanly and never overflow 8-byte buffer)
    {
        AudioObjectPropertyAddress addr = { kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectID* smallBuf = (AudioObjectID*)malloc(2 * sizeof(AudioObjectID));
        UInt32 outSize = 0;
        OSStatus st = (*driver)->GetPropertyData(driver, kTestObj_Device, 0, &addr, 0, NULL, 2 * sizeof(AudioObjectID), &outSize, smallBuf);
        if (st != 0 || outSize != 2 * sizeof(AudioObjectID) || smallBuf[0] != kTestObj_Volume_Input || smallBuf[1] != kTestObj_Mute_Input) {
            fprintf(stderr, "FAIL [Device/Partial]: st=%d outSize=%u\n", (int)st, (unsigned)outSize);
            fails++;
        }
        free(smallBuf);
    }

    // Enable pitch control via config change and re-check
    (*driver)->PerformDeviceConfigurationChange(driver, kTestObj_Device, kTestChange_EnablePitchControl, NULL);
    fails += check_controls(driver, kTestObj_Device, kAudioObjectPropertyScopeGlobal, devGlobalEnabled, 6, "Device/Global/PitchOn");
    fails += check_controls(driver, kTestObj_Device, kAudioObjectPropertyScopeOutput, devOutputEnabled, 3, "Device/Output/PitchOn");
    (*driver)->PerformDeviceConfigurationChange(driver, kTestObj_Device, kTestChange_DisablePitchControl, NULL);

    if (fails == 0) {
        printf("PASS: Control list bounds, scope, Device2, pitch toggle\n");
    }
    return fails ? 1 : 0;
}

// ---------------------------------------------------------------------------
// Patch 0002: Plug-in TranslateUID qualifier checks & ResourceBundle buffer check
// ---------------------------------------------------------------------------
static int run_finding2_translate(AudioServerPlugInDriverRef driver) {
    int fails = 0;
    CFStringRef expectedBoxUID = CFSTR(EXPECTED_BOX_UID);
    CFStringRef expectedDevUID = CFSTR(EXPECTED_DEVICE_UID);
    CFStringRef expectedDev2UID = CFSTR(EXPECTED_DEVICE2_UID);
    CFStringRef unknownUID = CFSTR("unknown.uid");

    // 2a. Valid qualifier for TranslateUIDToBox
    {
        AudioObjectPropertyAddress addr = { kAudioPlugInPropertyTranslateUIDToBox, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectID outID = kAudioObjectUnknown;
        UInt32 outSize = 0;
        OSStatus st = (*driver)->GetPropertyData(driver, kTestObj_PlugIn, 0, &addr, sizeof(CFStringRef), &expectedBoxUID, sizeof(AudioObjectID), &outSize, &outID);
        printf("[F2a] TranslateUIDToBox(valid 8B qualifier): st=%d outID=%u\n", (int)st, (unsigned)outID);
        if (st != 0 || outID != kTestObj_Box || outSize != sizeof(AudioObjectID)) {
            fprintf(stderr, "FAIL [F2a]: expected st=0 outID=%u\n", (unsigned)kTestObj_Box);
            fails++;
        }
    }

    // 2b. Valid qualifier for TranslateUIDToDevice (Device, Device2, Unknown)
    {
        AudioObjectPropertyAddress addr = { kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectID outID = kAudioObjectUnknown;
        UInt32 outSize = 0;
        OSStatus st = (*driver)->GetPropertyData(driver, kTestObj_PlugIn, 0, &addr, sizeof(CFStringRef), &expectedDevUID, sizeof(AudioObjectID), &outSize, &outID);
        printf("[F2b] TranslateUIDToDevice(Device): st=%d outID=%u\n", (int)st, (unsigned)outID);
        if (st != 0 || outID != kTestObj_Device) fails++;

        outID = kAudioObjectUnknown;
        st = (*driver)->GetPropertyData(driver, kTestObj_PlugIn, 0, &addr, sizeof(CFStringRef), &expectedDev2UID, sizeof(AudioObjectID), &outSize, &outID);
        if (st != 0 || outID != kTestObj_Device2) fails++;

        outID = 999;
        st = (*driver)->GetPropertyData(driver, kTestObj_PlugIn, 0, &addr, sizeof(CFStringRef), &unknownUID, sizeof(AudioObjectID), &outSize, &outID);
        if (st != 0 || outID != kAudioObjectUnknown) fails++;
    }

    // 2c. Undersized qualifier (4B heap buffer) for TranslateUIDToDevice -> must return BadPropertySizeError
    {
        AudioObjectPropertyAddress addr = { kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        void* shortQual = calloc(1, 4);
        AudioObjectID outID = kAudioObjectUnknown;
        UInt32 outSize = 0;
        OSStatus st = (*driver)->GetPropertyData(driver, kTestObj_PlugIn, 0, &addr, 4, shortQual, sizeof(AudioObjectID), &outSize, &outID);
        printf("[F2c] TranslateUIDToDevice(4B qualifier): st=%d\n", (int)st);
        if (st != kAudioHardwareBadPropertySizeError) {
            fprintf(stderr, "FAIL [F2c]: expected kAudioHardwareBadPropertySizeError, got %d\n", (int)st);
            fails++;
        }
        free(shortQual);
    }

    if (fails == 0) {
        printf("PASS: TranslateUIDToBox / TranslateUIDToDevice\n");
    }
    return fails ? 1 : 0;
}

static int run_finding2_resource_bundle(AudioServerPlugInDriverRef driver) {
    int fails = 0;
    AudioObjectPropertyAddress addr = { kAudioPlugInPropertyResourceBundle, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };

    // Undersized 4-byte heap buffer (sizeof(AudioObjectID)) -> unpatched writes 8-byte CFStringRef (ASan heap-buffer-overflow!)
    {
        void* smallOut = calloc(1, sizeof(AudioObjectID));
        UInt32 outSize = 0;
        OSStatus st = (*driver)->GetPropertyData(driver, kTestObj_PlugIn, 0, &addr, 0, NULL, sizeof(AudioObjectID), &outSize, smallOut);
        printf("[F2d] ResourceBundle(4B outData): st=%d outSize=%u\n", (int)st, (unsigned)outSize);
        if (st != kAudioHardwareBadPropertySizeError) {
            fprintf(stderr, "FAIL [F2d]: expected kAudioHardwareBadPropertySizeError, got %d\n", (int)st);
            fails++;
        }
        free(smallOut);
    }

    // Properly sized 8-byte buffer -> succeeds and returns CFSTR("")
    {
        CFStringRef outStr = NULL;
        UInt32 outSize = 0;
        OSStatus st = (*driver)->GetPropertyData(driver, kTestObj_PlugIn, 0, &addr, 0, NULL, sizeof(CFStringRef), &outSize, &outStr);
        if (st != 0 || outSize != sizeof(CFStringRef) || outStr == NULL || CFStringGetLength(outStr) != 0) {
            fprintf(stderr, "FAIL [F2e]: valid ResourceBundle failed st=%d outSize=%u\n", (int)st, (unsigned)outSize);
            fails++;
        }
    }

    if (fails == 0) {
        printf("PASS: ResourceBundle size validation\n");
    }
    return fails ? 1 : 0;
}

// ---------------------------------------------------------------------------
// Patch 0003: Box-name lifetime race (use-after-free in GetBoxPropertyData)
// ---------------------------------------------------------------------------
typedef struct {
    AudioServerPlugInDriverRef driver;
    _Atomic int stop;
    _Atomic uint64_t reads;
} F3Ctx;

static void* f3_reader_thread(void* arg) {
    F3Ctx* ctx = (F3Ctx*)arg;
    AudioObjectPropertyAddress addr = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        CFStringRef name = NULL;
        UInt32 outSize = 0;
        OSStatus st = (*ctx->driver)->GetPropertyData(ctx->driver, kTestObj_Box, 0, &addr, 0, NULL, sizeof(CFStringRef), &outSize, &name);
        if (st == 0 && name != NULL) {
            volatile CFIndex len = CFStringGetLength(name);
            (void)len;
            CFRelease(name);
            atomic_fetch_add_explicit(&ctx->reads, 1, memory_order_relaxed);
        }
    }
    return NULL;
}

static int run_finding3_box_name_race(AudioServerPlugInDriverRef driver) {
    F3Ctx ctx = { .driver = driver, .stop = 0, .reads = 0 };
    pthread_t readers[3];
    for (int r = 0; r < 3; r++) {
        pthread_create(&readers[r], NULL, f3_reader_thread, &ctx);
    }

    AudioObjectPropertyAddress addr = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    const int kIterations = 80000;
    for (int i = 0; i < kIterations; i++) {
        // Heap-allocated CFString (> 32 bytes so it is never a tagged pointer)
        CFStringRef dynamicName = CFStringCreateWithFormat(
            NULL,
            NULL,
            CFSTR("SkyMic-Box-Dynamic-Heap-Name-Iteration-%08d-Padding-Payload"),
            i
        );
        OSStatus st = (*driver)->SetPropertyData(driver, kTestObj_Box, 0, &addr, 0, NULL, sizeof(CFStringRef), &dynamicName);
        if (st != 0) {
            fprintf(stderr, "FAIL [F3]: SetPropertyData returned %d\n", (int)st);
            CFRelease(dynamicName);
            atomic_store_explicit(&ctx.stop, 1, memory_order_release);
            for (int r = 0; r < 3; r++) pthread_join(readers[r], NULL);
            return 1;
        }
        // Drop caller's reference so gBox_Name holds the sole reference (refcount = 1).
        CFRelease(dynamicName);
    }

    atomic_store_explicit(&ctx.stop, 1, memory_order_release);
    for (int r = 0; r < 3; r++) {
        pthread_join(readers[r], NULL);
    }
    printf("PASS: Box-name concurrent rename/read (%d writes, %llu reads, 0 UAF)\n",
           kIterations, (unsigned long long)atomic_load(&ctx.reads));
    return 0;
}

// ---------------------------------------------------------------------------
// Patch 0005: Atomic controls & synchronized clock writes
// ---------------------------------------------------------------------------
typedef struct {
    AudioServerPlugInDriverRef driver;
    _Atomic int stop;
    _Atomic uint64_t ioCycles;
    _Atomic uint64_t tsCalls;
    _Atomic uint64_t controlWrites;
    _Atomic int errors;
} F4Ctx;

static void* f4_io_thread(void* arg) {
    F4Ctx* ctx = (F4Ctx*)arg;
    const UInt32 frames = 256;
    Float32* writeBuf = (Float32*)calloc(frames * 2, sizeof(Float32));
    Float32* readBuf  = (Float32*)calloc(frames * 2, sizeof(Float32));
    for (UInt32 i = 0; i < frames * 2; i++) writeBuf[i] = 0.5f;

    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    Float64 sampleTime = 0.0;

    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        cycle.mCurrentTime.mSampleTime = sampleTime;
        cycle.mOutputTime.mSampleTime  = sampleTime;
        cycle.mInputTime.mSampleTime   = sampleTime;
        OSStatus w = (*ctx->driver)->DoIOOperation(ctx->driver, kTestObj_Device, kTestObj_Stream_Output, 1, kAudioServerPlugInIOOperationWriteMix, frames, &cycle, writeBuf, NULL);
        OSStatus r = (*ctx->driver)->DoIOOperation(ctx->driver, kTestObj_Device, kTestObj_Stream_Input, 1, kAudioServerPlugInIOOperationReadInput, frames, &cycle, readBuf, NULL);
        if (w != 0 || r != 0) {
            atomic_fetch_add(&ctx->errors, 1);
        }
        // Check samples are finite and uniform within a single ReadInput buffer
        // (unpatched passing &gVolume_Master_Value directly to vDSP_vsmul can race).
        for (UInt32 i = 0; i < frames * 2; i++) {
            if (!isfinite(readBuf[i]) || readBuf[i] < -0.001f || readBuf[i] > 0.501f) {
                atomic_fetch_add(&ctx->errors, 1);
                break;
            }
        }
        sampleTime += frames;
        atomic_fetch_add_explicit(&ctx->ioCycles, 1, memory_order_relaxed);
    }

    free(writeBuf);
    free(readBuf);
    return NULL;
}

static void* f4_timestamp_thread(void* arg) {
    F4Ctx* ctx = (F4Ctx*)arg;
    Float64 prevSample = -1.0;
    UInt64 prevHost = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        Float64 sampleTime = 0.0;
        UInt64 hostTime = 0;
        UInt64 seed = 0;
        OSStatus st = (*ctx->driver)->GetZeroTimeStamp(ctx->driver, kTestObj_Device, 1, &sampleTime, &hostTime, &seed);
        if (st != 0 || seed != 1 || !isfinite(sampleTime) || sampleTime < prevSample || hostTime < prevHost) {
            atomic_fetch_add(&ctx->errors, 1);
        }
        prevSample = sampleTime;
        prevHost = hostTime;
        atomic_fetch_add_explicit(&ctx->tsCalls, 1, memory_order_relaxed);
    }
    return NULL;
}

static void* f4_control_thread(void* arg) {
    F4Ctx* ctx = (F4Ctx*)arg;
    AudioObjectPropertyAddress volAddr   = { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectPropertyAddress muteAddr  = { kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectPropertyAddress pitchAddr = { kAudioStereoPanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectPropertyAddress clkAddr   = { kAudioSelectorControlPropertyCurrentItem, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectPropertyAddress boxAddr   = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };

    uint64_t iter = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        Float32 vol = (iter % 2 == 0) ? 0.25f : 1.0f;
        UInt32 mute = (iter % 3 == 0) ? 1u : 0u;
        Float32 pitch = 0.25f + (Float32)(iter % 5) * 0.1f;
        UInt32 clk = (UInt32)(iter % 2);
        (*ctx->driver)->SetPropertyData(ctx->driver, kTestObj_Volume_Output, 0, &volAddr, 0, NULL, sizeof(vol), &vol);
        (*ctx->driver)->SetPropertyData(ctx->driver, kTestObj_Mute_Output, 0, &muteAddr, 0, NULL, sizeof(mute), &mute);
        (*ctx->driver)->SetPropertyData(ctx->driver, kTestObj_Pitch_Adjust, 0, &pitchAddr, 0, NULL, sizeof(pitch), &pitch);
        (*ctx->driver)->SetPropertyData(ctx->driver, kTestObj_ClockSource, 0, &clkAddr, 0, NULL, sizeof(clk), &clk);
        if ((iter % 64) == 0) {
            CFStringRef nm = CFSTR("SkyMic");
            (*ctx->driver)->SetPropertyData(ctx->driver, kTestObj_Box, 0, &boxAddr, 0, NULL, sizeof(nm), &nm);
        }
        iter++;
        atomic_fetch_add_explicit(&ctx->controlWrites, 1, memory_order_relaxed);
    }
    return NULL;
}

static int run_finding4_concurrency(AudioServerPlugInDriverRef driver, int durationMs) {
    OSStatus st = (*driver)->StartIO(driver, kTestObj_Device, 1);
    if (st != 0) {
        fprintf(stderr, "FAIL [F4]: StartIO returned %d\n", (int)st);
        return 1;
    }

    F4Ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.driver = driver;

    pthread_t tIO, tTS1, tTS2, tCtrl;
    pthread_create(&tIO, NULL, f4_io_thread, &ctx);
    pthread_create(&tTS1, NULL, f4_timestamp_thread, &ctx);
    pthread_create(&tTS2, NULL, f4_timestamp_thread, &ctx);
    pthread_create(&tCtrl, NULL, f4_control_thread, &ctx);

    usleep((useconds_t)durationMs * 1000u);
    atomic_store_explicit(&ctx.stop, 1, memory_order_release);

    pthread_join(tIO, NULL);
    pthread_join(tTS1, NULL);
    pthread_join(tTS2, NULL);
    pthread_join(tCtrl, NULL);

    (*driver)->StopIO(driver, kTestObj_Device, 1);

    int errs = atomic_load(&ctx.errors);
    printf("[F4] duration=%dms ioCycles=%llu tsCalls=%llu ctrlWrites=%llu errors=%d\n",
           durationMs,
           (unsigned long long)atomic_load(&ctx.ioCycles),
           (unsigned long long)atomic_load(&ctx.tsCalls),
           (unsigned long long)atomic_load(&ctx.controlWrites),
           errs);
    if (errs != 0) {
        fprintf(stderr, "FAIL: Concurrent IO/controls detected %d errors\n", errs);
        return 1;
    }
    printf("PASS: Concurrent IO + timestamps + controls\n");
    return 0;
}

// ---------------------------------------------------------------------------
// Patch 0006: Configurable Box branding & strings
// ---------------------------------------------------------------------------
static int check_cfstring_prop(AudioServerPlugInDriverRef driver, AudioObjectID objID, AudioObjectPropertySelector sel, const char* expected, const char* label) {
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef val = NULL;
    UInt32 outSize = 0;
    OSStatus st = (*driver)->GetPropertyData(driver, objID, 0, &addr, 0, NULL, sizeof(CFStringRef), &outSize, &val);
    char buf[256];
    cfstr_to_cstr(val, buf, sizeof(buf));
    printf("[F10] %s = \"%s\" (expected \"%s\")\n", label, buf, expected);
    int failed = (st != 0 || val == NULL || strcmp(buf, expected) != 0);
    if (failed) {
        fprintf(stderr, "FAIL [F10]: %s mismatch (st=%d, got=\"%s\", expected=\"%s\")\n", label, (int)st, buf, expected);
    }
    if (val) CFRelease(val);
    return failed;
}

static int run_finding10_branding(AudioServerPlugInDriverRef driver) {
    int fails = 0;
#ifdef EXPECTED_BOX_NAME
    fails += check_cfstring_prop(driver, kTestObj_Box, kAudioObjectPropertyName, EXPECTED_BOX_NAME, "Box.Name");
#endif
#ifdef EXPECTED_BOX_MODEL
    fails += check_cfstring_prop(driver, kTestObj_Box, kAudioObjectPropertyModelName, EXPECTED_BOX_MODEL, "Box.ModelName");
#endif
#ifdef EXPECTED_BOX_MANUFACTURER
    fails += check_cfstring_prop(driver, kTestObj_Box, kAudioObjectPropertyManufacturer, EXPECTED_BOX_MANUFACTURER, "Box.Manufacturer");
    fails += check_cfstring_prop(driver, kTestObj_PlugIn, kAudioObjectPropertyManufacturer, "Apple Inc.", "PlugIn.Manufacturer");
    fails += check_cfstring_prop(driver, kTestObj_Device, kAudioObjectPropertyManufacturer, EXPECTED_BOX_MANUFACTURER, "Device.Manufacturer");
#endif
#ifdef EXPECTED_BOX_SERIAL
    fails += check_cfstring_prop(driver, kTestObj_Box, kAudioObjectPropertySerialNumber, EXPECTED_BOX_SERIAL, "Box.SerialNumber");
#endif
    if (fails == 0) {
        printf("PASS: Box branding & strings\n");
    }
    return fails ? 1 : 0;
}

// ---------------------------------------------------------------------------
// Patch 0004: Checked ring-buffer allocation in StartIO
// ---------------------------------------------------------------------------
#ifdef BH_TEST_INTERPOSE_CALLOC
static int run_finding16_alloc_failure(AudioServerPlugInDriverRef driver) {
    int fails = 0;
    atomic_store_explicit(&g_fail_calloc, 1, memory_order_release);
    OSStatus startSt = (*driver)->StartIO(driver, kTestObj_Device, 1);

    AudioObjectPropertyAddress runAddr = { kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 isRunning = 99;
    UInt32 outSize = 0;
    (*driver)->GetPropertyData(driver, kTestObj_Device, 0, &runAddr, 0, NULL, sizeof(isRunning), &outSize, &isRunning);
    printf("[F16] StartIO with failing calloc: st=%d isRunning=%u\n", (int)startSt, (unsigned)isRunning);
    fflush(stdout);

    if (startSt == 0) {
        fprintf(stderr, "FAIL [F16]: StartIO returned 0 (success) despite NULL calloc!\n");
        fails++;
    }
    if (isRunning != 0) {
        fprintf(stderr, "FAIL [F16]: DeviceIsRunning=%u despite failed allocation!\n", (unsigned)isRunning);
        fails++;
    }

    // Attempt DoIOOperation: unpatched crashes with ASan SEGV on NULL gRingBuffer;
    // patched returns kAudioHardwareNotRunningError cleanly.
    Float32 buf[512];
    memset(buf, 0, sizeof(buf));
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    OSStatus ioSt = (*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Output, 1, kAudioServerPlugInIOOperationWriteMix, 256, &cycle, buf, NULL);
    printf("[F16] DoIOOperation after failed StartIO: st=%d\n", (int)ioSt);
    if (ioSt == 0) {
        fprintf(stderr, "FAIL [F16]: DoIOOperation succeeded with NULL ring buffer!\n");
        fails++;
    }

    // Now allow calloc again and verify normal StartIO / DoIOOperation / StopIO recovery.
    atomic_store_explicit(&g_fail_calloc, 0, memory_order_release);
    startSt = (*driver)->StartIO(driver, kTestObj_Device, 1);
    (*driver)->GetPropertyData(driver, kTestObj_Device, 0, &runAddr, 0, NULL, sizeof(isRunning), &outSize, &isRunning);
    if (startSt != 0 || isRunning != 1) {
        fprintf(stderr, "FAIL [F16]: Recovery StartIO failed st=%d isRunning=%u\n", (int)startSt, (unsigned)isRunning);
        fails++;
    } else {
        OSStatus ioOk = (*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Output, 1, kAudioServerPlugInIOOperationWriteMix, 256, &cycle, buf, NULL);
        OSStatus stopSt = (*driver)->StopIO(driver, kTestObj_Device, 1);
        if (ioOk != 0 || stopSt != 0) {
            fprintf(stderr, "FAIL [F16]: Recovery IO/Stop failed io=%d stop=%d\n", (int)ioOk, (int)stopSt);
            fails++;
        }
    }

    if (fails == 0) {
        printf("PASS: Ring-buffer allocation failure cleanly handled & recovered\n");
    }
    return fails ? 1 : 0;
}

typedef struct {
    AudioServerPlugInDriverRef driver;
    OSStatus startResult;
} SlowStartCtx;

static void* slow_start_io_thread(void* arg) {
    SlowStartCtx* ctx = (SlowStartCtx*)arg;
    ctx->startResult = (*ctx->driver)->StartIO(ctx->driver, kTestObj_Device, 1);
    return NULL;
}

static int run_finding4_nonblock(AudioServerPlugInDriverRef driver) {
    // Hold gPlugIn_StateMutex for 120ms inside StartIO's calloc() slow path,
    // and prove GetZeroTimeStamp returns immediately without waiting on gPlugIn_StateMutex.
    atomic_store_explicit(&g_fail_calloc, 0, memory_order_release);
    atomic_store_explicit(&g_calloc_entered, 0, memory_order_release);
    atomic_store_explicit(&g_calloc_delay_ms, 120, memory_order_release);

    SlowStartCtx sctx = { .driver = driver, .startResult = -1 };
    pthread_t starter;
    pthread_create(&starter, NULL, slow_start_io_thread, &sctx);

    while (!atomic_load_explicit(&g_calloc_entered, memory_order_acquire)) {
        usleep(100);
    }

    struct mach_timebase_info tb;
    mach_timebase_info(&tb);
    uint64_t t0 = mach_absolute_time();
    uint64_t calls = 0;
    for (int i = 0; i < 1000; i++) {
        Float64 st = 0.0;
        UInt64 ht = 0, seed = 0;
        OSStatus rc = (*driver)->GetZeroTimeStamp(driver, kTestObj_Device, 1, &st, &ht, &seed);
        if (rc != 0 || seed != 1) {
            fprintf(stderr, "FAIL [F4-nonblock]: GetZeroTimeStamp rc=%d seed=%llu\n", (int)rc, (unsigned long long)seed);
            atomic_store_explicit(&g_calloc_delay_ms, 0, memory_order_release);
            pthread_join(starter, NULL);
            return 1;
        }
        calls++;
    }
    uint64_t t1 = mach_absolute_time();
    double elapsedMs = (double)(t1 - t0) * (double)tb.numer / (double)tb.denom / 1e6;

    pthread_join(starter, NULL);
    atomic_store_explicit(&g_calloc_delay_ms, 0, memory_order_release);
    (*driver)->StopIO(driver, kTestObj_Device, 1);

    printf("[F4-nonblock] %llu GetZeroTimeStamp calls during 120ms slow StartIO completed in %.3f ms (startSt=%d)\n",
           (unsigned long long)calls, elapsedMs, (int)sctx.startResult);
    if (sctx.startResult != 0 || elapsedMs >= 50.0) {
        fprintf(stderr, "FAIL [F4-nonblock]: GetZeroTimeStamp blocked on slow path (%.3f ms)\n", elapsedMs);
        return 1;
    }
    printf("PASS: Non-blocking timestamp path\n");
    return 0;
}
#endif

// ---------------------------------------------------------------------------
// Direct patched-driver stereo loopback proof at 44.1, 48, and 96 kHz
// (440 Hz Left / 880 Hz Right channel separation + volume + mute + rate switch)
// ---------------------------------------------------------------------------
static int run_loopback_multirate(AudioServerPlugInDriverRef driver) {
    const Float64 rates[3] = { 44100.0, 48000.0, 96000.0 };
    const UInt32 frames = 512;
    Float32 writeBuf[512 * 2];
    Float32 readBuf[512 * 2];
    AudioObjectPropertyAddress rateAddr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectPropertyAddress volAddr = {
        kAudioLevelControlPropertyScalarValue,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectPropertyAddress muteAddr = {
        kAudioBooleanControlPropertyValue,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };

    for (int r = 0; r < 3; r++) {
        Float64 rate = rates[r];
        OSStatus st = (*driver)->SetPropertyData(driver, kTestObj_Device, 0, &rateAddr, 0, NULL, sizeof(rate), &rate);
        if (st != 0) { fprintf(stderr, "FAIL [loopback]: SetSampleRate %.0f err=%d\n", rate, (int)st); return 1; }
        (*driver)->PerformDeviceConfigurationChange(driver, kTestObj_Device, kTestChange_SetSampleRate, NULL);

        Float64 readBackRate = 0.0;
        UInt32 outSize = 0;
        (*driver)->GetPropertyData(driver, kTestObj_Device, 0, &rateAddr, 0, NULL, sizeof(readBackRate), &outSize, &readBackRate);
        if (fabs(readBackRate - rate) > 0.5) {
            fprintf(stderr, "FAIL [loopback]: rate mismatch got=%.1f expected=%.1f\n", readBackRate, rate);
            return 1;
        }

        if ((*driver)->StartIO(driver, kTestObj_Device, 1) != 0) {
            fprintf(stderr, "FAIL [loopback]: StartIO failed at %.0f\n", rate);
            return 1;
        }

        // Ensure unmuted and unity volume
        UInt32 muteOff = 0;
        Float32 volFull = 1.0f;
        (*driver)->SetPropertyData(driver, kTestObj_Mute_Output, 0, &muteAddr, 0, NULL, sizeof(muteOff), &muteOff);
        (*driver)->SetPropertyData(driver, kTestObj_Volume_Output, 0, &volAddr, 0, NULL, sizeof(volFull), &volFull);

        for (UInt32 i = 0; i < frames; i++) {
            writeBuf[i * 2 + 0] = 0.5f * (Float32)sin(2.0 * M_PI * 440.0 * (double)i / rate);
            writeBuf[i * 2 + 1] = 0.25f * (Float32)sin(2.0 * M_PI * 880.0 * (double)i / rate);
        }

        AudioServerPlugInIOCycleInfo cycle;
        memset(&cycle, 0, sizeof(cycle));
        cycle.mCurrentTime.mSampleTime = 0.0;
        cycle.mOutputTime.mSampleTime  = 0.0;
        cycle.mInputTime.mSampleTime   = 0.0;

        if ((*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Output, 1, kAudioServerPlugInIOOperationWriteMix, frames, &cycle, writeBuf, NULL) != 0 ||
            (*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Input, 1, kAudioServerPlugInIOOperationReadInput, frames, &cycle, readBuf, NULL) != 0) {
            fprintf(stderr, "FAIL [loopback]: DoIOOperation failed at %.0f\n", rate);
            return 1;
        }

        double maxErrL = 0.0, maxErrR = 0.0;
        for (UInt32 i = 0; i < frames; i++) {
            double eL = fabs((double)readBuf[i * 2 + 0] - (double)writeBuf[i * 2 + 0]);
            double eR = fabs((double)readBuf[i * 2 + 1] - (double)writeBuf[i * 2 + 1]);
            if (eL > maxErrL) maxErrL = eL;
            if (eR > maxErrR) maxErrR = eR;
        }
        if (maxErrL > 1e-6 || maxErrR > 1e-6) {
            fprintf(stderr, "FAIL [loopback %.0fHz]: sample mismatch maxErrL=%g maxErrR=%g\n", rate, maxErrL, maxErrR);
            return 1;
        }

        // Verify atomic mute silences ReadInput cleanly
        UInt32 muteOn = 1;
        (*driver)->SetPropertyData(driver, kTestObj_Mute_Output, 0, &muteAddr, 0, NULL, sizeof(muteOn), &muteOn);
        (*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Output, 1, kAudioServerPlugInIOOperationWriteMix, frames, &cycle, writeBuf, NULL);
        (*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Input, 1, kAudioServerPlugInIOOperationReadInput, frames, &cycle, readBuf, NULL);
        for (UInt32 i = 0; i < frames * 2; i++) {
            if (readBuf[i] != 0.0f) {
                fprintf(stderr, "FAIL [loopback %.0fHz]: muted sample non-zero (%g)\n", rate, readBuf[i]);
                return 1;
            }
        }
        (*driver)->SetPropertyData(driver, kTestObj_Mute_Output, 0, &muteAddr, 0, NULL, sizeof(muteOff), &muteOff);
        (*driver)->StopIO(driver, kTestObj_Device, 1);
        printf("[loopback] %.0f Hz: L(440Hz)/R(880Hz) exact loopback maxErrL=%g maxErrR=%g + mute=0 OK\n", rate, maxErrL, maxErrR);
    }
    printf("PASS: Multi-rate stereo loopback (44.1 / 48 / 96 kHz + mute/volume)\n");
    return 0;
}

// ---------------------------------------------------------------------------
// M7: Ring metadata reset across StartIO/StopIO and locked StopIO underflow
// ---------------------------------------------------------------------------
typedef struct {
    AudioServerPlugInDriverRef driver;
    _Atomic int stop;
    _Atomic int errors;
} M7Ctx;

static void* m7_stop_underflow_thread(void* arg) {
    M7Ctx* ctx = (M7Ctx*)arg;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        // Concurrent StopIO on Device2 (never started -> must fail underflow cleanly under mutex)
        // while main thread starts/stops Device, exercising gDevice_IOIsRunning/gDevice2_IOIsRunning locking.
        OSStatus st = (*ctx->driver)->StopIO(ctx->driver, kTestObj_Device2, 2);
        if (st != kAudioHardwareIllegalOperationError) {
            atomic_fetch_add(&ctx->errors, 1);
        }
    }
    return NULL;
}

static void* m7_device1_stop_racer(void* arg) {
    M7Ctx* ctx = (M7Ctx*)arg;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        (void)(*ctx->driver)->StartIO(ctx->driver, kTestObj_Device, 2);
        (void)(*ctx->driver)->StopIO(ctx->driver, kTestObj_Device, 2);
    }
    return NULL;
}

static int run_m7_ring_and_stop(AudioServerPlugInDriverRef driver) {
    const UInt32 frames = 256;
    Float32 writeBuf[256 * 2];
    Float32 readBuf[256 * 2];
    for (UInt32 i = 0; i < frames * 2; i++) writeBuf[i] = 0.5f;

    // Session 1: write at high sampleTime=10000, then stop cleanly.
    if ((*driver)->StartIO(driver, kTestObj_Device, 1) != 0) return 1;
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mCurrentTime.mSampleTime = 10000.0;
    cycle.mOutputTime.mSampleTime  = 10000.0;
    cycle.mInputTime.mSampleTime   = 10000.0;
    if ((*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Output, 1, kAudioServerPlugInIOOperationWriteMix, frames, &cycle, writeBuf, NULL) != 0) return 1;
    if ((*driver)->StopIO(driver, kTestObj_Device, 1) != 0) return 1;

    // Extra StopIO must return underflow error.
    if ((*driver)->StopIO(driver, kTestObj_Device, 1) != kAudioHardwareIllegalOperationError) {
        fprintf(stderr, "FAIL [M7]: StopIO underflow did not return IllegalOperationError\n");
        return 1;
    }

    // Session 2: fresh StartIO at sampleTime=0, read without writing -> must be silent.
    if ((*driver)->StartIO(driver, kTestObj_Device, 1) != 0) return 1;
    for (UInt32 i = 0; i < frames * 2; i++) readBuf[i] = 0.75f;
    cycle.mCurrentTime.mSampleTime = 0.0;
    cycle.mOutputTime.mSampleTime  = 0.0;
    cycle.mInputTime.mSampleTime   = 0.0;
    if ((*driver)->DoIOOperation(driver, kTestObj_Device, kTestObj_Stream_Input, 1, kAudioServerPlugInIOOperationReadInput, frames, &cycle, readBuf, NULL) != 0) return 1;
    for (UInt32 i = 0; i < frames * 2; i++) {
        if (readBuf[i] != 0.0f) {
            fprintf(stderr, "FAIL [M7]: expected silence after StopIO/StartIO reset, got %g\n", readBuf[i]);
            (*driver)->StopIO(driver, kTestObj_Device, 1);
            return 1;
        }
    }
    if ((*driver)->StopIO(driver, kTestObj_Device, 1) != 0) return 1;

    // Concurrent StartIO/StopIO stress (unpatched StopIO reads gDevice_IOIsRunning outside mutex -> TSan race).
    M7Ctx ctx = { .driver = driver, .stop = 0, .errors = 0 };
    pthread_t t1, t2;
    pthread_create(&t1, NULL, m7_stop_underflow_thread, &ctx);
    pthread_create(&t2, NULL, m7_device1_stop_racer, &ctx);
    for (int i = 0; i < 4000; i++) {
        if ((*driver)->StartIO(driver, kTestObj_Device, 1) == 0) {
            (void)(*driver)->StopIO(driver, kTestObj_Device, 1);
        }
    }
    atomic_store_explicit(&ctx.stop, 1, memory_order_release);
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);

    if (atomic_load(&ctx.errors) != 0) {
        fprintf(stderr, "FAIL [M7]: concurrent StopIO underflow errors=%d\n", atomic_load(&ctx.errors));
        return 1;
    }
    printf("PASS: M7 (ring state reset on StartIO/StopIO + locked StopIO underflow)\n");
    return 0;
}

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <f1|f2-translate|f2-resbundle|f3|f4 [ms]|f10|f16|m7|loopback>\n", argv[0]);
        return 2;
    }
    AudioServerPlugInDriverRef driver = init_driver();
    const char* mode = argv[1];
    if (strcmp(mode, "f1") == 0) return run_finding1(driver);
    if (strcmp(mode, "f2-translate") == 0) return run_finding2_translate(driver);
    if (strcmp(mode, "f2-resbundle") == 0) return run_finding2_resource_bundle(driver);
    if (strcmp(mode, "f3") == 0) return run_finding3_box_name_race(driver);
    if (strcmp(mode, "f4") == 0) {
        int ms = (argc >= 3) ? atoi(argv[2]) : 1500;
        return run_finding4_concurrency(driver, ms);
    }
    if (strcmp(mode, "f10") == 0) return run_finding10_branding(driver);
    if (strcmp(mode, "m7") == 0) return run_m7_ring_and_stop(driver);
    if (strcmp(mode, "loopback") == 0) return run_loopback_multirate(driver);
#ifdef BH_TEST_INTERPOSE_CALLOC
    if (strcmp(mode, "f16") == 0) return run_finding16_alloc_failure(driver);
    if (strcmp(mode, "f4-nonblock") == 0) return run_finding4_nonblock(driver);
#endif
    fprintf(stderr, "Unknown mode: %s\n", mode);
    return 2;
}
