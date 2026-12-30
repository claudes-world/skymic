# SkyMic

SkyMic sends the microphone from an iPad or iPhone to a Mac over Tailscale. The Mac menu bar app plays the audio into BlackHole 2ch so any Mac app can select BlackHole 2ch as its audio input.

Status: 0.3.0 — early development, built from source; not yet on the App Store.

## Screenshots

| iPad sender | Mac receiver |
| --- | --- |
| ![SkyMic iPad app](docs/images/ipad.png) | ![SkyMic Mac menu bar app](docs/images/mac.png) |

## Credits

SkyMic would not exist without these open-source projects. Thank you!

- **[BlackHole](https://github.com/ExistentialAudio/BlackHole)** by Existential Audio is the virtual audio driver that lets a Mac app use sound from another app as a microphone. If it helps you, please [support Existential Audio](https://github.com/sponsors/ExistentialAudio). Today SkyMic plays into **BlackHole 2ch**, which you install yourself. We plan to ship an installer with a driver built from BlackHole's source code. That driver will be called SkyMic, because BlackHole's license keeps the BlackHole name for the official builds. Fixes we make to BlackHole stay in separate patches, so they can be offered back.
- **[Sill](https://github.com/Saffsanity/sill)** showed us how to recover the microphone on iOS after an interruption.
- **[Remote Microphone](https://github.com/wherexml/remote-microphone)** showed us how to record while other apps keep playing sound.
- **[WebRTC](https://webrtc.org/)** carries the sound, using the [Apple build by LiveKit](https://github.com/livekit/webrtc-xcframework).

SkyMic is an independent project and not affiliated with any of them. All notices and license texts are in [NOTICE](NOTICE) and [THIRD-PARTY.md](THIRD-PARTY.md).

## How it works

1. The iPad or iPhone app captures mono 48 kHz audio with a raw Core Audio unit (`VoiceProcessingIO` or `RemoteIO`) and keeps `AVAudioSession` in `.playAndRecord` with `.mixWithOthers` so other apps keep playing sound.
2. Both apps pair once over Tailscale TCP (default port `47611`) using a 12-symbol code and an ephemeral X25519 key exchange, storing a 32-byte shared key in Keychain.
3. Audio travels peer-to-peer over WebRTC (Opus mono speech, DTLS-SRTP) alongside a reliable ordered JSON control channel (`ctl`), restricted to the authenticated Tailscale IPv4 boundary.
4. The Mac app plays received audio only into `BlackHole2ch_UID` and never changes macOS default input or output devices.
5. When a network drop occurs, SkyMic builds a fresh replacement link alongside the old one and switches only when fresh audio arrives.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/PROTOCOL.md](docs/PROTOCOL.md) for full details.

## Requirements

- **iPad or iPhone:** iPadOS 17.0 or iOS 17.0 and later.
- **Mac:** macOS 14.0 and later.
- **Tailscale:** Installed and connected on both devices. The Mac app reads local Tailscale identity from the `tailscale` CLI.
- **BlackHole 2ch:** Installed on the Mac (downloaded separately; not included in this tree).
- **To build from source:** Xcode 16 or later (Swift 6) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

## Install

Prebuilt signed binaries and App Store releases are not published yet. Build both apps from source.

### 1. Install BlackHole 2ch on the Mac

BlackHole 2ch is not included in this repository or in SkyMic app bundles today. Download the installer from [existential.audio/blackhole](https://existential.audio/blackhole) (or install the `blackhole-2ch` Homebrew cask) and reboot if prompted.

### 2. Install Tailscale

Install and sign in to [Tailscale](https://tailscale.com/) on both the Mac and the iPad or iPhone so they share a tailnet.

## Build from source

No signing setup or Apple Developer account is needed to run the package tests or build unsigned apps for macOS and the iOS Simulator.

### Run static checks and package tests

```bash
./scripts/check-rules.sh
python3 Tools/sigcheck/vectors.py | diff -u Tools/sigcheck/vectors.json -

(cd Packages/MicLinkCore && swift test)
(cd Packages/MicOutput && swift test)
(cd Packages/MicLinkRTC && swift test)
(cd Tools/defaults-watch && swift test)
(cd Tools/tone-out && swift test)
```

`Packages/MicLinkRTC` fetches the pinned `LiveKitWebRTC` binary package via Swift Package Manager on first build. Live Tailscale tests in `MicLinkRTC` skip unless `MICLINK_TAILSCALE_IP` or `MICLINK_TWO_NODE_LISTEN` is set.

### Build the apps unsigned

Generate `SkyMic.xcodeproj`:

```bash
xcodegen generate --spec project.yml
```

Build the Mac menu bar app (ad-hoc signed, no team required):

```bash
xcodebuild -project SkyMic.xcodeproj -scheme MicLinkMac -configuration Debug build
```

Build the iPad/iPhone app for the iOS Simulator (unsigned):

```bash
xcodebuild -project SkyMic.xcodeproj -scheme iPadMic -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

### Changing the bundle identifier prefix

The default bundle identifiers are `do.claude.skymic`, `do.claude.skymic.mac`, `do.claude.skymic.tests`, and `do.claude.skymic.mac.tests`. All four targets derive from one setting in `project.yml` under `settings.base`:

```yaml
BUNDLE_ID_PREFIX: do.claude
```

To sign and run on your own device with your Apple Developer team, change `BUNDLE_ID_PREFIX` to your own reverse-DNS prefix (for example `com.example`), set `DEVELOPMENT_TEAM`, and re-run `xcodegen generate --spec project.yml`. For optional TestFlight uploads, copy `scripts/release.env.example` to `scripts/release.env` (gitignored) before running `scripts/provision.py` or `scripts/testflight.sh`.

## Pair and use

1. Open **SkyMic** on your Mac and click the menu bar icon.
2. Choose **Pair Device…**. SkyMic displays your Mac's Tailscale `IPv4:port` and a 12-symbol code valid for 10 minutes.
3. Open **SkyMic** on your iPad or iPhone and choose **Pair Mac**.
4. Paste the full line or type the Tailscale address and code. Confirm the Tailscale address matches what your Mac displays, then connect. (QR code scanning is not implemented yet.)
5. Tap **Start** on your iPad or iPhone while SkyMic is in the foreground. iOS requires foreground activation to start microphone capture.
6. In any Mac app, select **BlackHole 2ch** as the microphone input.

Notes on controls:

- **Mute** zeros audio samples on the iPad or iPhone before encoding while keeping the link alive. The mute state is **saved across Stop and app restarts** and applied before capture starts, so SkyMic never unmutes by itself after a restart.
- **Floating Control** (optional Picture-in-Picture floating window on iPad and iPhone) shows live status (`MIC ON` / `MUTED`) and lets you mute or unmute while using other apps without affecting other apps' audio. **Closing the floating window (`×`) mutes the microphone** and keeps it muted while capture stays running. Unmuting from the floating window is briefly guarded right after it opens (1.5 s), and requires two taps (`TAP AGAIN TO UNMUTE`) after an audio interruption, media services reset, or floating-window suspension. See [Apps/iPad/FloatingControl/README.md](Apps/iPad/FloatingControl/README.md) for details.
- **Voice Processing** is off by default; turning it on enables echo cancellation with minimum ducking of other apps.
- **Bluetooth Microphone** is opt-in.
- Only one iPad or iPhone can be paired with a Mac at a time. Pairing a new device replaces the previous one after key confirmation.

## Privacy

- **No central server and no account.** Devices connect directly over your Tailscale network. No STUN or TURN server is configured.
- **Nothing recorded.** SkyMic never writes audio to disk. A static check (`scripts/check-rules.sh`) rejects file-recording APIs in product code. Diagnostics stay in memory and omit Tailscale addresses, keys, codes, tags, and SDP.
- **Tailscale only.** TCP signalling binds to the Mac's Tailscale IPv4 address and interface and verifies peer membership via `tailscale status --json`. WebRTC audio stays gated until DTLS connects with the authenticated certificate fingerprint and the selected UDP pair matches the Tailscale boundary.
- **Mac microphone permission.** The Mac app only plays received audio into BlackHole 2ch and never listens to or records your Mac's microphone. macOS still asks for microphone access when SkyMic opens BlackHole 2ch because BlackHole 2ch exposes a virtual input alongside its output.

## Current status

Implemented and covered by automated tests in this tree today:

- Core protocol, pairing, key schedule, and pure sender/receiver state machines (`Packages/MicLinkCore`) with unit, invariant, mutation, and two-machine simulation tests.
- Raw Core Audio iPad capture (`Packages/MicAudio`) with bounded restart policy, real-time mute, simulator tone source, and iOS Simulator unit/lifecycle tests.
- Tailscale-only TCP signalling and WebRTC media/control transport (`Packages/MicLinkRTC`) with custom `LKRTCAudioDevice` adapters and unit/integration/stress tests.
- Output-only BlackHole 2ch Core Audio driver (`Packages/MicOutput`) with single-owner level-triggered device reconcile and a render-callback watchdog, tested with unit/stress suites and offline AUConverter verification at 44.1, 48, and 96 kHz (including live sample-rate changes) without modifying macOS default audio devices.
- SwiftUI iPad/iPhone sender app (`Apps/iPad`) and Mac menu bar receiver app (`Apps/Mac`) with typed and pasted pairing, optional video-only Picture-in-Picture floating mute control (`Apps/iPad/FloatingControl`), persisted mute state across Stop and app restarts (`MuteStateStore`), diagnostics views, state-render tests, effect-runner unit tests, floating-control tests, and mute-safety property tests.

Known issues and work not done yet:

- See [docs/KNOWN-LIMITS.md](docs/KNOWN-LIMITS.md) for current implementation limits.
- No public App Store release or Mac installer shipping SkyMic's own BlackHole-based audio driver yet (today the Mac app plays into BlackHole 2ch installed separately).
- QR code scanning UI and camera pairing flow are not implemented yet.
- Long-duration real-iPad hardware testing (real-device background continuity, acoustic latency, voice-processing attenuation, and impaired-network listening tests) has not been completed.

Internal Swift package and module names (`MicLinkCore`, `MicLinkRTC`, `MicLinkSignaling`, `MicAudio`, `MicOutput`) and wire protocol labels (`MicLink-Pair-v1`, `MicLink-Sig-v1`) stay unchanged.

## License

SkyMic uses two licenses depending on the folder, because the Mac app will ship together with a virtual audio driver built from BlackHole (GPL-3.0). Nothing from `Apps/Mac/` (or the planned `Driver/`) is used in the MIT-licensed folders.

| Folder | License |
| --- | --- |
| `Apps/Mac/` (and planned `Driver/`) | [GPL-3.0-only](LICENSES/GPL-3.0-only.txt) ([Apps/Mac/LICENSE](Apps/Mac/LICENSE)) |
| `Apps/iPad/`, `Apps/Shared/`, `Packages/`, `Tools/`, `scripts/`, `docs/` | [MIT](LICENSES/MIT.txt) |
| Adapted third-party files | Original license preserved (see [NOTICE](NOTICE), [THIRD-PARTY.md](THIRD-PARTY.md), [LICENSES/Apache-2.0.txt](LICENSES/Apache-2.0.txt)) |

See [LICENSE](LICENSE), [NOTICE](NOTICE), and [THIRD-PARTY.md](THIRD-PARTY.md).
