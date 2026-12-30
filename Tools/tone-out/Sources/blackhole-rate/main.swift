// SPDX-License-Identifier: MIT

import CoreAudio
import Foundation

// Helper for device verification scripts: reads or updates ONLY BlackHole2ch_UID's nominal sample rate.
// Never touches any other audio device or any default device property.

private let targetUID = "BlackHole2ch_UID"
private let sysObj = AudioObjectID(kAudioObjectSystemObject)

private func addr(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
}

private func findBlackHoleID() -> AudioObjectID? {
    var listAddr = addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(sysObj, &listAddr, 0, nil, &size) == noErr, size > 0 else {
        return nil
    }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sysObj, &listAddr, 0, nil, &size, &ids) == noErr else {
        return nil
    }

    for id in ids {
        var uidAddr = addr(kAudioDevicePropertyDeviceUID)
        var cfStr: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, &cfStr) == noErr,
              let retained = cfStr else {
            continue
        }
        if (retained.takeRetainedValue() as String) == targetUID {
            return id
        }
    }
    return nil
}

private func getSampleRate(_ id: AudioObjectID) -> Double? {
    var rateAddr = addr(kAudioDevicePropertyNominalSampleRate)
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    let status = AudioObjectGetPropertyData(id, &rateAddr, 0, nil, &size, &rate)
    return status == noErr ? rate : nil
}

private func setSampleRate(_ id: AudioObjectID, to targetRate: Double) -> OSStatus {
    var rateAddr = addr(kAudioDevicePropertyNominalSampleRate)
    var rate: Float64 = targetRate
    return AudioObjectSetPropertyData(
        id,
        &rateAddr,
        0,
        nil,
        UInt32(MemoryLayout<Float64>.size),
        &rate
    )
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fputs("usage: blackhole-rate get | set <hz> | supported\n", stderr)
    exit(2)
}

guard let deviceID = findBlackHoleID() else {
    fputs("ERROR: \(targetUID) not found\n", stderr)
    exit(1)
}

switch cmd {
case "get":
    guard let rate = getSampleRate(deviceID) else {
        fputs("ERROR: failed to read nominal sample rate for \(targetUID)\n", stderr)
        exit(1)
    }
    print(String(format: "%.0f", rate))
    exit(0)

case "supported":
    var rangesAddr = addr(kAudioDevicePropertyAvailableNominalSampleRates)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &rangesAddr, 0, nil, &size) == noErr, size > 0 else {
        fputs("ERROR: failed to read supported sample rates\n", stderr)
        exit(1)
    }
    let count = Int(size) / MemoryLayout<AudioValueRange>.size
    var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
    guard AudioObjectGetPropertyData(deviceID, &rangesAddr, 0, nil, &size, &ranges) == noErr else {
        fputs("ERROR: failed to query supported sample rates\n", stderr)
        exit(1)
    }
    for r in ranges {
        if r.mMinimum == r.mMaximum {
            print(String(format: "%.0f", r.mMinimum))
        } else {
            print(String(format: "%.0f..%.0f", r.mMinimum, r.mMaximum))
        }
    }
    exit(0)

case "set":
    guard args.count == 2, let targetRate = Double(args[1]), targetRate > 0 else {
        fputs("usage: blackhole-rate set <hz>\n", stderr)
        exit(2)
    }
    let before = getSampleRate(deviceID) ?? 0
    if abs(before - targetRate) < 1.0 {
        print(String(format: "unchanged %.0f", before))
        exit(0)
    }
    let status = setSampleRate(deviceID, to: targetRate)
    guard status == noErr else {
        fputs("ERROR: failed to set nominal sample rate to \(targetRate) (OSStatus \(status))\n", stderr)
        exit(1)
    }
    let deadline = Date().addingTimeInterval(2.0)
    while Date() < deadline {
        if let current = getSampleRate(deviceID), abs(current - targetRate) < 1.0 {
            print(String(format: "changed %.0f -> %.0f", before, current))
            exit(0)
        }
        usleep(20_000)
    }
    let current = getSampleRate(deviceID) ?? 0
    fputs("ERROR: timed out waiting for \(targetUID) rate \(targetRate) (read back \(current))\n", stderr)
    exit(1)

default:
    fputs("usage: blackhole-rate get | set <hz> | supported\n", stderr)
    exit(2)
}
