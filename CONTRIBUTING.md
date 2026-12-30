# Contributing to SkyMic

## Licensing of contributions

Contributions are accepted under the license of the folder they touch:

- `Apps/Mac/` (and the planned `Driver/` directory): **GPL-3.0-only** ([LICENSES/GPL-3.0-only.txt](LICENSES/GPL-3.0-only.txt), [Apps/Mac/LICENSE](Apps/Mac/LICENSE)).
- `Apps/iPad/`, `Apps/Shared/`, `Packages/`, `Tools/`, `scripts/`, and `docs/`: **MIT** ([LICENSES/MIT.txt](LICENSES/MIT.txt)).

Keep the license boundary strict:

- Never copy, import, or link code from `Apps/Mac/` (or the planned `Driver/`) into `Apps/iPad/`, `Apps/Shared/`, `Packages/`, or `Tools/`.
- Put an `// SPDX-License-Identifier:` line matching the folder's license (`GPL-3.0-only` or `MIT`) at the top of every new Swift and C source file (or on line 2 immediately after `// swift-tools-version:` in `Package.swift`).
- Never remove or alter the license or attribution headers on adapted third-party files.

## Build and test

Requirements: macOS 14+, Xcode 16+ (Swift 6), [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Python 3.

### Bundle identifier prefix

All targets in `project.yml` derive their bundle identifiers (`do.claude.skymic`, `.mac`, `.tests`, `.mac.tests`) and the iPad URL type name from one setting under `settings.base`:

```yaml
BUNDLE_ID_PREFIX: do.claude
```

Change `BUNDLE_ID_PREFIX` (and set `DEVELOPMENT_TEAM`) in `project.yml` before signing for a physical device, then regenerate `SkyMic.xcodeproj`.

### Static checks and protocol vectors

Run these from the repository root before opening a pull request:

```bash
./scripts/check-rules.sh
python3 Tools/sigcheck/vectors.py | diff -u Tools/sigcheck/vectors.json -
```

### Swift packages and helper tools

```bash
(cd Packages/MicLinkCore && swift test)
(cd Packages/MicOutput && swift test)
(cd Packages/MicLinkRTC && swift test)
(cd Tools/defaults-watch && swift test)
(cd Tools/tone-out && swift test)
```

`Packages/MicAudio` targets iOS 17+ (`UIKit` / `AVAudioSession`). Build and test the apps via `xcodebuild` after generating the project:

```bash
xcodegen generate --spec project.yml

# Unsigned Mac app build and unit tests
xcodebuild -project SkyMic.xcodeproj -scheme MicLinkMac -configuration Debug build
xcodebuild -project SkyMic.xcodeproj -scheme MicLinkMac -configuration Debug test

# Unsigned iOS Simulator build
xcodebuild -project SkyMic.xcodeproj -scheme iPadMic -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

For BlackHole 2ch offline conversion checks on macOS (without opening live audio hardware):

```bash
./scripts/verify-mac-output.sh --no-live-audio
```

## Rules for real-time audio threads

Code running on Core Audio IO threads (`CMicCaptureRT`, `CMicOutputRT`, `CToneOutRT`, `CaptureFanOut`, `CaptureAudioGate`, `PlayoutRouter`, `PlayoutDeviceAdapter`) must follow strict real-time rules:

1. **No heap allocation or deallocation.** Do not call `malloc`, `calloc`, `free`, Swift class initializers, ARC retain/release that can trigger deinit, or resizing collections on an audio callback thread. Preallocate all PCM and scratch buffers off the audio thread before starting the unit.
2. **No locks or blocking.** Never acquire a mutex, `NSLock`, `OSAllocatedUnfairLock`, semaphore, `DispatchQueue.sync`, or Swift actor hop on an audio thread. Use C11 `_Atomic` loads/stores and wait-free counters.
3. **No logging or I/O.** Never log, print, touch the filesystem, or call Objective-C / Swift runtime reflection on an audio thread.
4. **Quiescent callback replacement.** Changing a capture sink (`replaceSink`) or playout pull (`replacePull`) must disable the old slot and wait off the audio thread until every in-flight callback in that slot has exited before returning or freeing the old context.
5. **Single output source.** Never mix multiple playout pulls into BlackHole. Only one verified receiver link feeds the output at a time; unrouted links drain on a discard timer off the audio device.
6. **Fail-closed gating.** Capture delivery checks the link's atomic authorization word on the audio thread and drops samples when unverified or gated. Playout checks authorization before and after pulling and zeros the output buffer if authorization changed mid-pull.

## Product invariants

- **Never record audio to disk.** `AVAudioFile`, `ExtAudioFile`, `AudioFileCreate`, `AudioFileWrite`, `AVAudioRecorder`, and `AVAssetWriter` are forbidden in `Apps/` and `Packages/`.
- **Never change macOS default audio devices.** Any reference to `kAudioHardwarePropertyDefault*` is forbidden in `Apps/` and `Packages/`.
- **Never use `AVAudioEngine.installTap` in capture code.** Use raw `AudioUnit` (`VoiceProcessingIO` / `RemoteIO`) with the C real-time layer.
- **Never log secrets or media.** Pairing codes, shared keys, HMAC tags, SDP, and raw audio samples must never be logged, written to disk, or placed in UI/Codable diagnostics models.
- **Keep `MicLinkCore` pure.** State machines take monotonic milliseconds (`nowMs: UInt64`) and an injected UUID generator, with no wall-clock calls, no threads, and no I/O.
- **Keep protocol labels and wire formats compatible.** Any change to framing, key derivation, or `ctl` JSON schemas must update `docs/PROTOCOL.md`, `Tools/sigcheck/vectors.py`, and `Tools/sigcheck/vectors.json` together.
