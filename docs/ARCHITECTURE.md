# SkyMic Architecture

This document describes the codebase structure, module boundaries, state machines, audio pipeline, and threading rules as implemented today.

## Repository layout

```text
Packages/
  MicLinkCore/     Pure Swift 6 contracts, pairing & session crypto/codecs,
                   control JSON codec, restart & loop-guard policies,
                   SenderMachine and ReceiverMachine (zero external dependencies)
  MicAudio/        iOS 17+ raw Core Audio capture (VoiceProcessingIO / RemoteIO),
                   C real-time callback layer (CMicCaptureRT), AVAudioSession policy,
                   simulator tone generator
  MicLinkRTC/      Two products:
                   - MicLinkRTC: WebRTC peer management, SDP boundary filter,
                     custom LKRTCAudioDevice adapters, atomic audio gates, playout router
                   - MicLinkSignaling: Tailscale CLI identity, local interface lookup,
                     framed TCP listener and staggered parallel client
  MicOutput/       macOS 14+ output-only AUHAL driver bound strictly to BlackHole2ch_UID,
                   C real-time callback layer (CMicOutputRT), HAL device watcher

Apps/
  Shared/          Shared monotonic alarm scheduler, deduplicating NWPathMonitor,
                   latest-snapshot coalescer, diagnostics sanitizer, RTT freshness tracker,
                   DEBUG-only Unix control socket & stage timing recorder
  iPad/            iPad/iPhone SwiftUI sender app, SenderEffectRunner, Keychain credential
                   coordinator, MuteStateStore (persisted mute and two-tap state),
                   FloatingControl (optional video-only PiP floating mute window),
                   lifecycle monitor, pairing and diagnostics views
  Mac/             macOS MenuBarExtra receiver app, ReceiverEffectRunner, pairing sheet
                   coordinator, bounded termination coordinator, output sample analyzer

Tools/
  sigcheck/        Independent Python test-vector generator (vectors.py) and golden vectors.json
  defaults-watch/  macOS CLI verifying zero Core Audio default-device changes
  tone-out/        macOS CLI verifying BlackHole 2ch output, AUConverter rates, and optional read-back
  two-node/        Two-host Tailscale packet capture and WebRTC interoperability harness

scripts/
  check-rules.sh       Static checks for forbidden audio-recording, default-device, and tap APIs
  bootstrap.sh         Installs/checks XcodeGen and generates SkyMic.xcodeproj
  generate-icon.py     Generates the 1024x1024 RGB app icon (stdlib Python)
  verify-mac-output.sh Runs MicOutput/tool tests, offline AUConverter checks, and optional live BlackHole checks
  provision.py         Optional App Store Connect & isolated-keychain signing helper (env/config driven)
  testflight.sh        Optional archive, export, verify, and TestFlight upload script (env/config driven)
  release.env.example  Template configuration for provision.py and testflight.sh
```

Note: internal Swift package and module names (`MicLinkCore`, `MicLinkRTC`, `MicLinkSignaling`, `MicAudio`, `MicOutput`) keep their existing names while user-visible app names and text say **SkyMic**.

## Dependency graph

```text
Apps/iPad  ──▶ MicLinkCore, MicCapture (MicAudio), MicLinkRTC, MicLinkSignaling
Apps/Mac   ──▶ MicLinkCore, MicLinkRTC, MicLinkSignaling, MicOutput

MicAudio          ──▶ MicLinkCore
MicOutput         ──▶ MicLinkCore
MicLinkSignaling  ──▶ MicLinkCore
MicLinkRTC        ──▶ MicLinkCore, LiveKitWebRTC (livekit/webrtc-xcframework 150.7871.10)
MicLinkCore       ──▶ Foundation, CryptoKit, Security (Apple system frameworks only)
```

## Pure state machines and effect runners

Both apps isolate all connection, recovery, credential, and timer logic in pure Swift 6 value-type state machines inside `MicLinkCore`:

- **`SenderMachine`** (`Packages/MicLinkCore/Sources/MicLinkCore/Machine/SenderMachine.swift`) drives the iPad/iPhone app.
- **`ReceiverMachine`** (`Packages/MicLinkCore/Sources/MicLinkCore/Machine/ReceiverMachine.swift`) drives the Mac app.

Each machine exposes a single synchronous step function:

```swift
mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect]
```

### Design invariants

1. **Single serialized runner queue.** `SenderEffectRunner` and `ReceiverEffectRunner` execute all alarm drains, incoming events, `machine.step(...)` calls, and returned effects serially on one `runnerQueue` in exact array order. Async adapter completions enqueue back onto `runnerQueue` rather than re-entering mid-batch.
2. **Monotonic millisecond clock and tokenized alarms.** Timers are one-shot keys `(TimerKind, linkID?)` with monotonic tokens. Before stepping any new event, due alarms are drained ordered by `(dueMs, token)`. Stale or cancelled tokens do nothing.
3. **One paired device at a time.** Pairing stores at most one active `PeerRecord` and one separate pending replacement record (expiring after 10 minutes) in Keychain. All store mutations run through one serialized coordinator (`iPadCredentialCoordinator` on iPad, `CoreCredentialExecutor` on Mac), which delivers `.credential(active:)` synchronously to the runner before returning from the store write.
4. **No ICE restart and no rollback.** Every link has a fresh `UUID` session and one Offer/Answer negotiation. When recovery is needed, the sender opens a fresh candidate link `B` alongside incumbent `A`. On the Mac, the first verified link to carry fresh advancing audio (or verified known pause when no `A` exists) becomes `A`, and the other link is closed.
5. **Audio arrival drives liveness.** Recovery is triggered by missing audio packets reported in `ctl` `health` messages (every 500 ms) or missing reports, never by transient ICE state changes. While capture is in a known pause (`starting`, `recovering`, `interrupted`, `noInputAvailable`, `microphoneCoveredOrMuted`, `needsForeground`), reports alone keep the link alive. On the Mac, a delayed control channel (`receiverSenderDeadlineMs = 3000 ms`) while a verified link is running marks control as delayed without silencing active audio; missing audio (`1500 ms`) silences playout and arms a 60-second drop timer.
6. **Clean shutdown.** Both machines support a terminal `Event.shutdown` that emits all resource-release effects once under the old epoch, advances the epoch, and ignores all later events. On macOS, `MacTerminationCoordinator` coordinates `runner.shutdown()`, `blackHoleOutput.stopAndWait(...)`, `detachPullAndWait()`, `listener.stop(token:)`, and `executor.stop()` behind a bounded one-shot deadline so quit never hangs.

## iPad capture pipeline (`MicAudio`)

`MicrophoneCapture` owns `AVAudioSession` and a raw Core Audio unit (`VoiceProcessingIO` when voice processing is on, `RemoteIO` when off). WebRTC never opens a capture device or modifies `AVAudioSession`.

- **Session configuration (`AudioSessionController`):** `.playAndRecord` with `.mixWithOthers`, `.defaultToSpeaker`, and `.allowBluetoothA2DP`; `.allowBluetoothHFP` is added only when the user enables Bluetooth Microphone. Mode is `.voiceChat` with voice processing on and `.default` when off. Preferred rate is 48 kHz and preferred IO buffer duration is 10 ms.
- **Preferred input loop guard (`PreferredInputLoopGuard`):** Because `.voiceChat` implicitly enables Bluetooth HFP, SkyMic prefers the built-in mic when Bluetooth Microphone is off (without overriding wired or USB inputs) behind a cooldown and sliding-window guard so route notifications cannot loop.
- **Real-time layer (`CMicCaptureRT`):** Preallocated mono Int16 PCM buffer, lock-free atomic mute zeroing before the sink, RMS dBFS meter, gap/zero-run accounting, silent output render callback when `VoiceProcessingIO` enables its output bus, and a two-slot quiescent `replaceSink` protocol so retired sinks cannot be called after replacement returns.
- **Recovery (`RestartPolicy`):** Bounded sliding-window restarts (5 restarts per 10 s, exponential backoff starting at 0.1 s), 2-second silent-start check (up to 2 consecutive), 1-second stall detection, 5-second interruption polling, and media services reset handling (`needsUserStart`).
- **Simulator builds:** Debug iOS Simulator builds compile with `-DMICLINK_SIMULATOR_TONE`, using `SimulatorToneRunner` instead of opening a real microphone.

## Floating window and persistent mute (`Apps/iPad/FloatingControl`, `MuteStateStore`)

- **Video-only Picture-in-Picture floating control (`FloatingControl`):** Built on `AVPictureInPictureController` and `AVSampleBufferDisplayLayer` with a host timebase, bounded `CVPixelBufferPool` rendering, zero audio tracks, and zero `AVAudioSession` interaction so other apps keep playing sound uninterrupted.
- **Single-owner mute serialization and persistence (`SenderEffectRunner`, `MuteStateStore`):** Every local mute or unmute action (from the in-app button or the floating window) is serialized on `SenderEffectRunner`'s `runnerQueue`. The authoritative `(muted, requiresTwoTapUnmute)` state is written via `MuteStateStore` before confirmation snapshots are published, restored across Stop and app restarts, and applied to `MicrophoneCapture` before capture starts so SkyMic never leaks unmuted audio on relaunch.
- **Close-mutes and accidental-unmute guards:** Every Pause from the floating window mutes unconditionally in every state. Closing the floating window via `×` delivers an AVKit Pause and therefore mutes the microphone and keeps it muted while capture stays running. Unmuting from the floating window is guarded for 1,500 ms after the window opens and requires two taps (`TAP AGAIN TO UNMUTE`) after an audio interruption, media services reset, or floating-window suspension. See [Apps/iPad/FloatingControl/README.md](../Apps/iPad/FloatingControl/README.md).

## WebRTC transport and custom audio devices (`MicLinkRTC`)

SkyMic uses `livekit/webrtc-xcframework` (`150.7871.10`) with custom `LKRTCAudioDevice` implementations on both platforms:

- **Sender side:** `CaptureFanOut` registers once as the capture sink and feeds up to two `CaptureDeviceAdapter` instances (incumbent `A` and candidate `B`). Each adapter is guarded by `CaptureAudioGate` and a per-link atomic `LinkAudioAuthorization` word. No sample leaves until the link is committed, ICE and DTLS are connected, the selected UDP pair matches the Tailscale boundary, and the state machine opens `.gate(true)`.
- **Receiver side:** `PlayoutRouter` connects at most one verified `PlayoutDeviceAdapter` to `BlackHoleOutput` (never mixing two links). Each `PlayoutDeviceAdapter` verifies `LinkAudioAuthorization` before and after pulling from WebRTC on the audio device thread and zeros the buffer if authorization closed mid-pull. When a link is not routed to BlackHole (or BlackHole is absent), a 10 ms discard timer keeps pulling from WebRTC's NetEq buffer so audio never piles up.
- **WebRTC configuration (`RTCFactoryConfig`, `SDPProcessor`):**
  - Process-wide field trials set once before creating `LKRTCPeerConnectionFactory`: `WebRTC-IceHandshakeDtls/Enabled/WebRTC-EnableDtlsPqc/Disabled/` (never enabling `WebRTC-Network-UseNWPathMonitor`). Disabling post-quantum hybrid key exchange keeps DTLS 1.3 + X25519 + ECDSA flights inside Tailscale's 1280-byte MTU so DTLS-in-STUN piggybacking fits in single UDP packets.
  - Receiver Answer forces `a=setup:passive` when the Offer offers `a=setup:actpass`, making the sender the DTLS client so `ClientHello` rides on the first STUN Binding Request.
  - `iceCheckIntervalStrongConnectivity = 250`, `iceCheckIntervalWeakConnectivity = 25`, `iceCheckMinInterval = 2`, `enableSctpSnap = true`.
  - Opus mono (`stereo=0`), 32 kbps target bitrate, 20 ms `ptime`, `useinbandfec=1`, `usedtx=0`, `rtcpAudioReportIntervalMs = 1000`, RED excluded.

## Mac audio output (`MicOutput`)

`BlackHoleOutput` and `CoreAudioOutputBackend` drive an output-only AUHAL unit bound strictly to the device whose UID equals `BlackHole2ch_UID`:

- **Strict binding:** After `kAudioOutputUnitProperty_CurrentDevice`, the device ID is read back and checked. At least 2 output channels and a valid stream format are required before starting. There is no fallback to any other device.
- **Client format and sample rates:** Client format is 48 kHz, 2 channels, interleaved Int16 (WebRTC duplicates mono to stereo). AUHAL converts to BlackHole's nominal sample rate (tested at 44.1, 48, and 96 kHz, including live rate changes that rebuild the unit).
- **Real-time layer (`CMicOutputRT`):** Two-slot wait-free quiescent `replacePull`, atomic RMS dBFS meter, callback gap/duration counters, and a preallocated discard drain buffer.
- **Device lifetime and watching (`DeviceWatch`):** Output starts when the Mac commits an Answer and stops 5 seconds after the last committed link closes (or immediately on sleep or quit). HAL listeners track device list changes, `DeviceIsAlive`, nominal sample rate changes, and audio daemon restarts.
- **Default devices untouched:** Product code never queries or writes `kAudioHardwarePropertyDefault*`.

## Diagnostics and release boundaries

- In-memory diagnostics (`SenderDiagnostics`, `ReceiverDiagnostics`, `LinkedCaptureDiagnostics`) pass through `DiagnosticsSanitizer`, replacing link UUIDs with per-report opaque aliases (`link-1`, `link-2`) and restricting failure reporting to fixed categories and allowlisted `(domain, code)` pairs.
- `Apps/iPad/App/PrivacyInfo.xcprivacy` declares zero tracking, zero collected data types, and reasons for `UserDefaults` (`CA92.1`) and system boot time (`35F9.1`); embedded `LiveKitWebRTC.framework` ships its own `PrivacyInfo.xcprivacy`. `Apps/iPad/Info.plist` omits unused local-network and URL-scheme keys and leaves `ITSAppUsesNonExemptEncryption` unset so export compliance is answered directly in App Store Connect.
- Debug helpers (`DebugUnixControlServer`, `DebugStageTimingRecorder`, `iPadDebugSupport`, `MacDebugSupport`, `DebugChirpDetector`, `DebugOutputProbe`) are excluded from Release builds in `project.yml`.
