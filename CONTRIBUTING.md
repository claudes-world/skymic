# Contributing to SkyMic

## Licensing of contributions

Contributions use the license of the folder they touch:

- `Apps/Mac/`, `Driver/`, `scripts/build-mac-installer.sh`, and `scripts/tests/*`: **GPL-3.0-only** ([LICENSES/GPL-3.0-only.txt](LICENSES/GPL-3.0-only.txt), [Apps/Mac/LICENSE](Apps/Mac/LICENSE), [Driver/LICENSE](Driver/LICENSE)).
- `Apps/iPad/`, `Apps/Shared/`, `Packages/`, `Tools/`, other `scripts/`, and `docs/`: **MIT** ([LICENSES/MIT.txt](LICENSES/MIT.txt)).

Keep the license boundary clear:

- Never copy, import, or link code from `Apps/Mac/` or `Driver/` into `Apps/iPad/`, `Apps/Shared/`, `Packages/`, or `Tools/`.
- Never edit files inside `Driver/BlackHole/` directly. Keep fixes to BlackHole as separate topic patches in `Driver/patches/`.
- Put an `// SPDX-License-Identifier:` line matching the folder's license (`GPL-3.0-only` or `MIT`) at the top of every new SkyMic Swift and C source file (or on line 2 right after `// swift-tools-version:` in `Package.swift`).
- Never remove or alter the license or attribution headers on adapted third-party files.

## Build and test

Requirements: macOS 14+, Xcode 16+ (Swift 6), [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Python 3.

### Bundle identifier prefix

All five targets in `project.yml` (`iPadMic`, `iPadMicWidgets`, `iPadMicTests`, `MicLinkMac`, `MicLinkMacTests`) derive their bundle identifiers from one setting under `settings.base`:

```yaml
BUNDLE_ID_PREFIX: do.claude
```

Change `BUNDLE_ID_PREFIX` (and set `DEVELOPMENT_TEAM`) in `project.yml` before signing for a physical device, then regenerate `SkyMic.xcodeproj`.

### Static checks and protocol checks

Run these from the repository root before opening a pull request:

```bash
./scripts/check-rules.sh
python3 Tools/sigcheck/vectors.py | diff -u Tools/sigcheck/vectors.json -
python3 Tools/v1-interop-check.py
```

### Swift packages, helper tools, and driver proofs

```bash
(cd Packages/MicLinkCore && swift test)
(cd Packages/MicOutput && swift test)
(cd Packages/MicLinkRTC && swift test)
(cd Tools/defaults-watch && swift test)
(cd Tools/tone-out && swift test)

./Driver/build-driver.sh
./Driver/tests/run-driver-proofs.sh
./scripts/tests/test-installer-build-checks.sh
```

`Packages/MicAudio` targets iOS 17+ (`UIKit` / `AVAudioSession`). Build and test the apps and widget extension with `xcodebuild` after generating the project:

```bash
xcodegen generate --spec project.yml

# Unsigned Mac app build and unit tests
xcodebuild -project SkyMic.xcodeproj -scheme MicLinkMac -configuration Debug build
xcodebuild -project SkyMic.xcodeproj -scheme MicLinkMac -configuration Debug test

# Unsigned iOS Simulator build (includes SkyMicWidgets extension)
xcodebuild -project SkyMic.xcodeproj -scheme iPadMic -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -DMICLINK_SIMULATOR_TONE' \
  build
```

For offline Mac output conversion checks without opening live audio hardware:

```bash
./scripts/verify-mac-output.sh --no-live-audio
```

## Rules for real-time audio threads

Code running on Core Audio IO threads (`CMicCaptureRT`, `CMicOutputRT`, `CMicLinkRT`, `CToneOutRT`) must follow real-time rules:

1. **No heap allocation or deallocation.** Do not call `malloc`, `calloc`, `free`, Swift class initializers, ARC retain/release that can trigger deinit, or resizing collections on an audio callback thread. Preallocate all PCM and ring buffers off the audio thread before starting.
2. **No locks or blocking.** Never acquire a mutex, `NSLock`, `OSAllocatedUnfairLock`, semaphore wait, `DispatchQueue.sync`, or Swift actor hop on an audio thread. Use C11 `_Atomic` loads/stores and lock-free SPSC ring cursors.
3. **No logging or I/O.** Never log, print, touch the filesystem, or call Objective-C / Swift runtime reflection on an audio thread.
4. **Quiescent callback replacement.** Changing a capture sink (`replaceSink`) or playout pull (`replacePull`) must disable the old slot and wait off the audio thread until in-flight callbacks exit before returning or freeing the old context.
5. **Single output source.** Never mix multiple playout pulls into the virtual output device. Only one verified receiver link feeds the output at a time; unrouted links drain on the playout worker off the audio device.
6. **Fail-closed gating.** Capture delivery checks authorization atomically and drops samples when unverified or gated. Playout suspends immediately on revocation and verifies authorization on the playout worker before publishing samples to the ring.

## Product invariants

- **Never record audio to disk.** `AVAudioFile`, `ExtAudioFile`, `AudioFileCreate`, `AudioFileWrite`, `AVAudioRecorder`, and `AVAssetWriter` are forbidden in `Apps/` and `Packages/`.
- **Never change macOS default audio devices.** Any reference to `kAudioHardwarePropertyDefault*` is forbidden in `Apps/` and `Packages/`.
- **Never use `AVAudioEngine.installTap` in capture code.** Use raw `AudioUnit` (`VoiceProcessingIO` / `RemoteIO`) with the C real-time layer.
- **Never log secrets or media.** Pairing codes, shared keys, HMAC tags, SDP, and raw audio samples must never be logged, written to disk, or placed in UI/Codable diagnostics models.
- **Keep `MicLinkCore` pure.** State machines take monotonic milliseconds (`nowMs: UInt64`) and an injected UUID generator, with no wall-clock calls, no threads, and no I/O.
- **Keep protocol labels and wire formats aligned.** Any change to framing, key derivation, or `ctl` JSON schemas must update `docs/PROTOCOL.md`, `Tools/sigcheck/vectors.py`, `Tools/sigcheck/vectors.json`, and `Tools/v1-interop-check.py` together.
