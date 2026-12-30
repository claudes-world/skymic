# SkyMic Architecture

This document describes the codebase layout, module boundaries, state machines, audio pipeline, and threading rules in SkyMic 0.4.0.

## Repository layout

```text
Driver/
  BlackHole/       Verbatim upstream ExistentialAudio/BlackHole v0.7.3 source and license
  patches/         Separate topic patches (0001-0007) applied at build time
  installer/       Mac installer/uninstaller HTML/XML panels, skymic-pkg-helper.c,
                   entitlements, and checked-in third-party redistribution licenses
  tests/           Offline driver patch proofs (UBSan/GuardMalloc + Simulator ASan/TSan)
                   and live Core Audio verification tools
  build-driver.sh  Builds universal SkyMic.driver from staged BlackHole + patches
  config.env       Driver bundle ID, UID, channel, and branding settings
  UPSTREAM.PIN     Pinned upstream BlackHole release tag and commit hash

Packages/
  MicLinkCore/     Pure Swift 6 contracts, pairing and session crypto/codecs,
                   protocol v2 control JSON codec (with remote mute), restart and
                   loop-guard policies, SenderMachine and ReceiverMachine
  MicAudio/        iOS 17+ raw Core Audio capture (VoiceProcessingIO / RemoteIO),
                   C real-time callback layer (CMicCaptureRT), AVAudioSession policy,
                   simulator tone generator
  MicLinkRTC/      Two products:
                   - MicLinkRTC: WebRTC peer management, SDP boundary filter,
                     lock-free SPSC PCM rings (CMicLinkRT), permanent RT workers
                     (CaptureWorker, PlayoutWorker), pure route state machines
                     (CaptureRouteMachine, PlayoutRouteMachine), RouteWatchdog
                   - MicLinkSignaling: Tailscale CLI identity, local interface lookup,
                     framed TCP listener and staggered parallel client
  MicOutput/       macOS 14+ output-only AUHAL driver binding SkyMic first
                   (do.claude.skymic_UID) and BlackHole 2ch second (BlackHole2ch_UID),
                   C real-time callback layer (CMicOutputRT), HAL device watcher

Apps/
  Shared/          Shared monotonic alarm scheduler, deduplicating NWPathMonitor,
                   latest-snapshot coalescer, diagnostics sanitizer, RTT freshness tracker,
                   DEBUG-only Unix control socket and stage timing recorder
  iPad/            iPad/iPhone SwiftUI sender app, SenderEffectRunner, Keychain credential
                   coordinator, MuteStateStore, FloatingControl (video-only PiP window),
                   LiveActivity manager, LiveActivityShared (attributes and explicit
                   SetMuteIntent), Widgets (SkyMicWidgets Live Activity extension)
  Mac/             macOS MenuBarExtra receiver app, ReceiverEffectRunner, floating screen
                   island (FloatingIslandController/Model/View), AboutSkyMicView, pairing
                   sheet coordinator, bounded termination coordinator, output analyzer

Tools/
  sigcheck/        Independent Python test-vector generator (vectors.py) and golden vectors.json
  v1-interop-check.py  Bidirectional protocol v1 (0.3.0) vs v2 (0.4.0) rejection check
  defaults-watch/  macOS CLI verifying zero Core Audio default-device changes
  tone-out/        macOS CLI verifying output rates, AUConverter conversion, and read-back
  two-node/        Two-host Tailscale packet capture and WebRTC interoperability harness

scripts/
  check-rules.sh           Static checks for forbidden recording, default-device, and tap APIs
  bootstrap.sh             Installs or checks XcodeGen and generates SkyMic.xcodeproj
  generate-icon.py         Generates the 1024x1024 RGB app icon (stdlib Python)
  build-mac-installer.sh   Builds SkyMic-<version>.pkg and SkyMic-Uninstaller-<version>.pkg
  verify-mac-output.sh     Runs MicOutput/tool tests and offline/live output checks
  tests/                   Offline installer build-gate tests and isolated helper folder tests
  provision.py             Optional App Store Connect and isolated-keychain signing helper
  testflight.sh            Optional archive, export, verify, and TestFlight upload script
  release.env.example      Template configuration for provision.py and testflight.sh
```

Internal Swift package and module names (`MicLinkCore`, `MicLinkRTC`, `MicLinkSignaling`, `MicAudio`, `MicOutput`) keep their existing names while user-visible app names and copy say **SkyMic**.

## Dependency graph

```text
Apps/iPad         ──▶ iPadMicWidgets (embedded), MicLinkCore, MicCapture (MicAudio),
                      MicLinkRTC, MicLinkSignaling
Apps/iPad/Widgets ──▶ LiveActivityShared (AppIntents + ActivityKit, no network, no App Group)
Apps/Mac          ──▶ MicLinkCore, MicLinkRTC, MicLinkSignaling, MicOutput

MicAudio          ──▶ MicLinkCore
MicOutput         ──▶ MicLinkCore
MicLinkSignaling  ──▶ MicLinkCore
MicLinkRTC        ──▶ MicLinkCore, CMicLinkRT, LiveKitWebRTC (150.7871.10)
MicLinkCore       ──▶ Foundation, CryptoKit, Security (Apple system frameworks only)
Driver/           ──▶ CoreAudio, CoreFoundation, Accelerate (standalone HAL plug-in)
```

Nothing from GPL-3.0-only folders (`Apps/Mac/`, `Driver/`) is imported by MIT folders (`Apps/iPad/`, `Apps/Shared/`, `Packages/`, `Tools/`).

## Pure state machines and effect runners

Both apps keep connection, recovery, credential, remote-mute, and timer logic in pure Swift 6 value-type state machines inside `MicLinkCore`:

- **`SenderMachine`** (`Packages/MicLinkCore/Sources/MicLinkCore/Machine/SenderMachine.swift`) drives the iPad and iPhone app.
- **`ReceiverMachine`** (`Packages/MicLinkCore/Sources/MicLinkCore/Machine/ReceiverMachine.swift`) drives the Mac app.

Each machine exposes one synchronous step function:

```swift
mutating func step(_ event: Event, nowMs: UInt64, newID: () -> UUID) -> [Effect]
```

### Design invariants

1. **Single serialized runner queue.** `SenderEffectRunner` and `ReceiverEffectRunner` run alarm drains, incoming events, `machine.step(...)`, and returned effects serially on one `runnerQueue` in order. Async adapter completions enqueue back onto `runnerQueue`.
2. **Monotonic millisecond clock and tokenized alarms.** Timers are one-shot keys `(TimerKind, linkID?)` with monotonic tokens. Before stepping a new event, due alarms drain ordered by `(dueMs, token)`. Stale or cancelled tokens do nothing.
3. **One paired device at a time.** Pairing stores at most one active `PeerRecord` and one pending replacement record (expiring after 10 minutes) in Keychain. All store writes run through one serialized coordinator, delivering `.credential(active:)` synchronously before returning.
4. **No ICE restart and no rollback.** Every link has a fresh `UUID` session and one Offer/Answer exchange. When recovery is needed, the sender opens a fresh link `B` beside `A`. On the Mac, the first verified link carrying advancing audio (or verified known pause when no `A` exists) becomes `A`, and the other link closes.
5. **Audio arrival drives liveness.** Recovery uses audio packet counts reported in `ctl` `health` messages (every 500 ms) or missing reports, not transient ICE state changes. While capture is in a known pause (`starting`, `recovering`, `interrupted`, `noInputAvailable`, `microphoneCoveredOrMuted`, `needsForeground`), reports alone keep the link alive. On the Mac, a delayed control channel marks control as delayed without silencing active audio; missing audio silences playout and arms a 60-second drop timer.
6. **iPad-owned mute and explicit remote mute (protocol v2).** The iPad or iPhone owns mute state and a monotonic `muteRev` counter. Every surface on both devices sends an explicit Mute or Unmute value, never a toggle. Remote Unmute requests include the Mac's last seen `muteRev` and are refused if `muteRev` changed; Mute requests are always accepted. If confirmation times out, control expires, or audio arrives while muted, the Mac shows `"Mute unknown"` with live waves.
7. **Clean shutdown.** Both machines support a terminal `Event.shutdown` that emits release effects once under the old epoch, advances the epoch, and ignores later events. On macOS, `MacTerminationCoordinator` closes the runner, output, listener, and executors behind a bounded deadline.

## iPad and iPhone capture, Floating Control, and Live Activity

- **Raw Core Audio capture (`MicAudio`):** `MicrophoneCapture` owns `AVAudioSession` and a raw Core Audio unit (`VoiceProcessingIO` when voice processing is on, `RemoteIO` when off). WebRTC never opens a capture device or touches `AVAudioSession`. `AudioSessionController` uses `.playAndRecord` with `.mixWithOthers`, `.defaultToSpeaker`, `.allowBluetoothA2DP`, and opt-in `.allowBluetoothHFP`. `CMicCaptureRT` runs lock-free atomic mute zeroing, RMS metering, and quiescent sink replacement. Debug Simulator builds compile with `-DMICLINK_SIMULATOR_TONE`.
- **Floating Control (`Apps/iPad/FloatingControl`):** Video-only Picture-in-Picture window on `AVPictureInPictureController` and `AVSampleBufferDisplayLayer` with zero audio tracks and zero `AVAudioSession` interaction. Closing it (`×`) mutes the microphone. Unmuting is guarded briefly after open and requires two taps after an interruption, media reset, or suspension. See [Apps/iPad/FloatingControl/README.md](../Apps/iPad/FloatingControl/README.md).
- **Live Activity and Dynamic Island (`Apps/iPad/LiveActivity`, `Apps/iPad/LiveActivityShared`, `Apps/iPad/Widgets`):** `LiveActivityManager` drives ActivityKit updates within an 8-hour background budget (120 waveform updates before switching to a native SwiftUI elapsed timer; reserve-only mode from 200 updates). Buttons use explicit parameterized `AppIntent` actions (`SetMuteIntent`), never toggle intents. `SkyMicWidgets` uses no App Group and omits Mac names and IP addresses.
- **Persistent mute (`MuteStateStore`):** `SenderEffectRunner` saves `(muted, requiresTwoTapUnmute)` before publishing confirmation snapshots and restores mute state before starting capture after a stop or app restart.

## WebRTC transport and audio route (`MicLinkRTC`, `CMicLinkRT`)

SkyMic uses `livekit/webrtc-xcframework` (`150.7871.10`) with custom `LKRTCAudioDevice` implementations and one permanent real-time worker per direction (`CaptureWorker`, `PlayoutWorker`). Core Audio callbacks touch only preallocated lock-free SPSC PCM rings (`CMicLinkRT`) and atomic wakeups, never WebRTC or Swift locks. `RouteWatchdog` monitors worker progress using process execution time rather than wall clock. See [docs/AUDIO-ROUTE.md](AUDIO-ROUTE.md) for the full threading model, state machines, and lock order.

WebRTC configuration (`RTCFactoryConfig`, `SDPProcessor`):

- Field trials set once before creating `LKRTCPeerConnectionFactory`: `WebRTC-IceHandshakeDtls/Enabled/WebRTC-EnableDtlsPqc/Disabled/`.
- Receiver Answer sets `a=setup:passive` when Offer proposes `a=setup:actpass`, making the sender the DTLS client.
- `enableSctpSnap = true`, Opus mono (`stereo=0`), 32 kbps target bitrate, 20 ms `ptime`, `useinbandfec=1`, `usedtx=0`, RED excluded.

## Mac audio output, floating island, and virtual driver (`MicOutput`, `Apps/Mac`, `Driver`)

- **Output device selection (`KnownOutputDevices`, `BlackHoleOutput`):** `BlackHoleOutput` and `IdleBlackHolePresenceWatcher` share one capability-aware UID selector: **`do.claude.skymic_UID` (`SkyMic`) first, `BlackHole2ch_UID` (`BlackHole 2ch`) second**. After binding AUHAL, the device ID is read back and verified. Product code never reads or writes `kAudioHardwarePropertyDefault*`. AUHAL requests a per-process 256-frame buffer and converts 48 kHz stereo Int16 to the device's nominal rate (tested at 44.1, 48, and 96 kHz, including live rate changes).
- **Mac floating island (`FloatingIslandController`, `FloatingIslandModel`, `FloatingIslandView`):** Non-activating floating panel near the menu bar. Expanding, collapsing, dragging, muting, unmuting, and menu toggles never activate SkyMic or take keyboard focus. Dedicated windows (Diagnostics, Pairing, About, microphone permission) activate intentionally.
- **Virtual audio driver (`Driver/`):** Built from verbatim Existential Audio BlackHole v0.7.3 in `Driver/BlackHole/` plus separate topic patches in `Driver/patches/` (`0001`–`0007`), using SkyMic's own bundle ID (`do.claude.skymic.driver`), factory UUID, device UID (`do.claude.skymic_UID`), and icon (`Driver/SkyMic.icns`).
- **Mac installer and uninstaller (`scripts/build-mac-installer.sh`, `Driver/installer/`):** Packages `/Applications/SkyMic.app` and `/Library/Audio/Plug-Ins/HAL/SkyMic.driver` into `SkyMic-<version>.pkg` and builds a matching `SkyMic-Uninstaller-<version>.pkg`. Both package scripts carry `skymic-pkg-helper`, which checks directory ancestry, ownership, bundle IDs, and executable SHA-256 hashes, restarts `/usr/sbin/coreaudiod` once, and detects macOS Core Audio plug-in overload (`>= 200` plug-ins).

## Diagnostics and release boundaries

- In-memory diagnostics pass through `DiagnosticsSanitizer`, replacing link UUIDs with opaque aliases (`link-1`, `link-2`) and keeping keys, codes, tags, SDP, and audio out of diagnostics.
- `Apps/iPad/App/PrivacyInfo.xcprivacy` declares zero tracking, zero collected data types, and reasons for `UserDefaults` (`CA92.1`) and system boot time (`35F9.1`). `Apps/iPad/Widgets/PrivacyInfo.xcprivacy` declares zero tracking and no required-reason APIs. `Apps/iPad/Info.plist` sets `ITSAppUsesNonExemptEncryption` to `false`, enables `NSSupportsLiveActivities`, and omits unused local-network and URL-scheme keys.
- Debug helpers (`DebugUnixControlServer`, `DebugStageTimingRecorder`, `iPadDebugSupport`, `MacDebugSupport`, `DebugChirpDetector`, `DebugOutputProbe`) are excluded from Release builds in `project.yml`.
