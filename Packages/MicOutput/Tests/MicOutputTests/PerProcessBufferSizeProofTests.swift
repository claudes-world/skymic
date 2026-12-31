// SPDX-License-Identifier: MIT

import AudioToolbox
import CoreAudio
import Foundation
import MicLinkCore
import os
import XCTest

@testable import MicOutput

/// Proves `BlackHoleOutput`'s AUHAL requests a 256-frame buffer strictly for our own process
/// and NEVER changes the buffer size setting or fires property-change notifications in other apps.
final class PerProcessBufferSizeProofTests: XCTestCase {

    func testOutputUnitRequests256FramesForOwnProcessWithoutChangingOtherAppSetting() throws {
        let backend = CoreAudioOutputBackend()
        guard let initialDev = backend.findDevice(exactUID: BlackHoleOutput.requiredDeviceUID),
              initialDev.isAlive else {
            throw XCTSkip("BlackHole2ch_UID not installed on this machine")
        }

        // Compile a tiny standalone observer process that opens BlackHole 2ch WITHOUT requesting 256
        // and records its own kAudioDevicePropertyBufferFrameSize, render frames, and property notifications.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-perproc-buf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srcURL = tmpDir.appendingPathComponent("observer.c")
        let binURL = tmpDir.appendingPathComponent("observer")
        let observerC = #"""
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static atomic_uint g_min_frames = 999999;
static atomic_uint g_max_frames = 0;
static atomic_uint g_cb_count = 0;
static atomic_uint g_prop_changes = 0;

static AudioObjectID find_blackhole(void) {
    AudioObjectPropertyAddress addr = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) return kAudioObjectUnknown;
    UInt32 n = size / sizeof(AudioObjectID);
    AudioObjectID ids[128];
    if (n > 128) n = 128;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, ids);
    AudioObjectPropertyAddress uidAddr = { kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    for (UInt32 i = 0; i < n; i++) {
        CFStringRef uid = NULL; UInt32 us = sizeof(uid);
        if (AudioObjectGetPropertyData(ids[i], &uidAddr, 0, NULL, &us, &uid) == noErr && uid) {
            char buf[256] = {0};
            CFStringGetCString(uid, buf, sizeof(buf), kCFStringEncodingUTF8);
            CFRelease(uid);
            if (strcmp(buf, "BlackHole2ch_UID") == 0) return ids[i];
        }
    }
    return kAudioObjectUnknown;
}

static UInt32 get_dev_buf(AudioObjectID dev) {
    UInt32 v = 0, s = sizeof(v);
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &s, &v) == noErr && v > 0) return v;
    addr.mScope = kAudioObjectPropertyScopeGlobal;
    AudioObjectGetPropertyData(dev, &addr, 0, NULL, &s, &v);
    return v;
}

static OSStatus render_cb(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 nFrames, AudioBufferList *ioData) {
    (void)ref; (void)ts; (void)bus;
    atomic_fetch_add(&g_cb_count, 1);
    unsigned curMin = atomic_load(&g_min_frames);
    while (nFrames < curMin && !atomic_compare_exchange_weak(&g_min_frames, &curMin, nFrames)) {}
    unsigned curMax = atomic_load(&g_max_frames);
    while (nFrames > curMax && !atomic_compare_exchange_weak(&g_max_frames, &curMax, nFrames)) {}
    *flags |= kAudioUnitRenderAction_OutputIsSilence;
    for (UInt32 i = 0; i < ioData->mNumberBuffers; i++) {
        if (ioData->mBuffers[i].mData) memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
    }
    return noErr;
}

int main(void) {
    AudioObjectID dev = find_blackhole();
    if (dev == kAudioObjectUnknown) return 2;
    UInt32 before = get_dev_buf(dev);
    AudioObjectPropertyAddress bAddrOut = { kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    AudioObjectPropertyAddress bAddrGlob = { kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectAddPropertyListenerBlock(dev, &bAddrOut, dispatch_get_global_queue(0, 0), ^(UInt32 n, const AudioObjectPropertyAddress *a) {
        (void)n; (void)a; atomic_fetch_add(&g_prop_changes, 1);
    });
    AudioObjectAddPropertyListenerBlock(dev, &bAddrGlob, dispatch_get_global_queue(0, 0), ^(UInt32 n, const AudioObjectPropertyAddress *a) {
        (void)n; (void)a; atomic_fetch_add(&g_prop_changes, 1);
    });

    AudioComponentDescription desc = { kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0 };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    AudioUnit unit = NULL;
    AudioComponentInstanceNew(comp, &unit);
    UInt32 zero = 0, one = 1;
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &zero, sizeof(zero));
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, sizeof(one));
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, sizeof(dev));
    AudioStreamBasicDescription asbd = {48000, kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, sizeof(asbd));
    AURenderCallbackStruct cb = { render_cb, NULL };
    AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));
    AudioUnitInitialize(unit);
    AudioOutputUnitStart(unit);

    printf("READY before=%u\n", before);
    fflush(stdout);

    // Wait for EOF on stdin to terminate cleanly after BlackHoleOutput finishes.
    char ch = 0;
    (void)read(0, &ch, 1);

    UInt32 after = get_dev_buf(dev);
    AudioOutputUnitStop(unit);
    AudioUnitUninitialize(unit);
    AudioComponentInstanceDispose(unit);
    printf("RESULT before=%u after=%u cb=%u minF=%u maxF=%u propChanges=%u\n",
           before, after, atomic_load(&g_cb_count), atomic_load(&g_min_frames), atomic_load(&g_max_frames), atomic_load(&g_prop_changes));
    fflush(stdout);
    return 0;
}
"""#
        try observerC.write(to: srcURL, atomically: true, encoding: .utf8)

        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        clang.arguments = [
            "-O2", srcURL.path,
            "-framework", "AudioToolbox",
            "-framework", "CoreAudio",
            "-framework", "CoreFoundation",
            "-o", binURL.path,
        ]
        try clang.run()
        clang.waitUntilExit()
        XCTAssertEqual(clang.terminationStatus, 0, "Failed to compile observer helper")

        let obs = Process()
        obs.executableURL = binURL
        let inPipe = Pipe()
        let outPipe = Pipe()
        obs.standardInput = inPipe
        obs.standardOutput = outPipe
        try obs.run()

        // Wait for observer to print READY
        let outHandle = outPipe.fileHandleForReading
        var acc = ""
        let readyDeadline = Date().addingTimeInterval(15.0)
        while !acc.contains("READY ") && Date() < readyDeadline {
            if let chunk = try? outHandle.availableData, !chunk.isEmpty, let s = String(data: chunk, encoding: .utf8) {
                acc += s
            } else {
                usleep(20_000)
            }
        }
        XCTAssertTrue(acc.contains("READY "), "Observer did not start cleanly: \(acc)")

        // Now start our production BlackHoleOutput in THIS process!
        let output = BlackHoleOutput()
        let observedSizes = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let runningSem = DispatchSemaphore(value: 0)
        output.onState = { _, st in
            if st == .running {
                runningSem.signal()
            }
        }
        output.replacePull { samples, frames, format in
            memset(samples, 0, frames * format.channels * MemoryLayout<Int16>.size)
            observedSizes.withLock { sizes in
                if sizes.count < 100 { sizes.append(frames) }
            }
        }
        output.setRunning(true, token: 1)
        XCTAssertEqual(runningSem.wait(timeout: .now() + .seconds(15)), .success, "BlackHoleOutput failed to reach .running")

        // Wait until our own 256-frame output observes at least 50 callbacks (~270 ms at 48 kHz)
        // AND at least 400 ms of monotonic time has passed so the separate 512-frame observer has >10 callbacks.
        let runStartNs = DispatchTime.now().uptimeNanoseconds
        let runDeadline = Date().addingTimeInterval(15.0)
        while Date() < runDeadline {
            let haveCallbacks = observedSizes.withLock { $0.count >= 50 }
            let elapsedEnough = (DispatchTime.now().uptimeNanoseconds - runStartNs) >= 400_000_000
            if haveCallbacks && elapsedEnough { break }
            usleep(10_000)
        }

        let metrics = output.metricsSnapshot()
        let sizes = observedSizes.withLock { $0 }
        output.stopAndWait(token: 2)
        output.detachPullAndWait()

        // Signal observer to finish and read its summary.
        inPipe.fileHandleForWriting.closeFile()
        obs.waitUntilExit()
        if let rest = try? outHandle.readToEnd(), let s = String(data: rest, encoding: .utf8) {
            acc += s
        }
        XCTAssertEqual(obs.terminationStatus, 0)

        print("PER_PROC_256_PROOF ownBuf=\(metrics.deviceBufferFrames) ownCallbackFrames=\(Set(sizes).sorted()) observer=\(acc.trimmingCharacters(in: .whitespacesAndNewlines))")

        // Assert our own process received 256-frame buffer and callbacks.
        XCTAssertEqual(metrics.deviceBufferFrames, 256)
        XCTAssertTrue(sizes.contains(256), "Expected 256-frame callbacks in our process, got \(Set(sizes))")

        // Parse observer output: before == after (unchanged!), minF == maxF == before, propChanges == 0!
        guard let resultLine = acc.split(separator: "\n").first(where: { $0.hasPrefix("RESULT ") }) else {
            return XCTFail("Missing observer RESULT line in: \(acc)")
        }
        var kv: [String: Int] = [:]
        for part in resultLine.split(separator: " ").dropFirst() {
            let pieces = part.split(separator: "=")
            if pieces.count == 2, let val = Int(pieces[1]) {
                kv[String(pieces[0])] = val
            }
        }
        XCTAssertGreaterThan(kv["cb"] ?? 0, 10)
        XCTAssertEqual(kv["before"], kv["after"], "Other process's device buffer frame size changed!")
        XCTAssertEqual(kv["minF"], kv["before"], "Other process received callbacks with altered min frame size!")
        XCTAssertEqual(kv["maxF"], kv["before"], "Other process received callbacks with altered max frame size!")
        XCTAssertEqual(kv["propChanges"], 0, "Other process received spurious bufferFrameSize property change notifications!")
        XCTAssertNotEqual(kv["before"], 256, "Observer should have kept the default 512-frame size independent of our 256 request")
    }
}
