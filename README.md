# SkyMic

SkyMic sends the microphone from an iPad or iPhone to a Mac over Tailscale. The Mac app plays that sound into a virtual audio device so any Mac app can pick it as a microphone.

Status: **0.4.1** — early development. The Mac app has a [signed installer](https://github.com/claudes-world/skymic/releases). The iPad and iPhone app is not on the App Store yet; build it from source. Both apps must run version 0.4.0 or 0.4.1 (protocol v2).

## Credits

SkyMic would not exist without these open-source projects. Thank you!

- **The SkyMic audio driver is built from [BlackHole](https://github.com/ExistentialAudio/BlackHole) by Existential Audio.** BlackHole is the virtual audio driver that lets a Mac app use sound from another app as a microphone. If it helps you, please [donate to Existential Audio](https://github.com/sponsors/ExistentialAudio). Only the virtual audio device itself has its own name (`SkyMic`), because BlackHole's license keeps the BlackHole name for official builds. Upstream BlackHole source stays verbatim in `Driver/BlackHole/`, and fixes we make to BlackHole stay in separate patches under `Driver/patches/` so they can be offered back upstream.
- **[Sill](https://github.com/Saffsanity/sill)** showed us how to recover the microphone on iOS after an interruption.
- **[Remote Microphone](https://github.com/wherexml/remote-microphone)** showed us how to capture while other apps keep playing sound.
- **[WebRTC](https://webrtc.org/)** carries the encrypted audio stream, using the [Apple build by LiveKit](https://github.com/livekit/webrtc-xcframework).

SkyMic is an independent project and is not affiliated with any of them. All notices and license texts are in [NOTICE](NOTICE), [THIRD-PARTY.md](THIRD-PARTY.md), and [Driver/NOTICE](Driver/NOTICE).

**Sorry, France.** SkyMic isn't in your App Store. It encrypts your microphone, and your government wants paperwork before anyone may hand you that. The source code is right here, though.

## Screenshots

| iPad sender | Mac menu bar receiver |
| --- | --- |
| ![SkyMic iPad app](docs/images/ipad.png) | ![SkyMic Mac menu bar app](docs/images/mac.png) |

| Mac floating island with mute | iPhone Dynamic Island Live Activity |
| --- | --- |
| ![SkyMic Mac floating island](docs/images/mac-island.png) | ![SkyMic iPhone Dynamic Island](docs/images/dynamic-island.png) |

| Floating window (mic on) | Floating window (muted) |
| --- | --- |
| ![SkyMic floating window mic on](docs/images/floating-mic-on.png) | ![SkyMic floating window muted](docs/images/floating-muted.png) |

| Mac menu bar using SkyMic driver (paused) | Mac island (Unmute disabled while paused) |
| --- | --- |
| ![SkyMic Mac menu bar with SkyMic output](docs/images/mac-paused-muted.png) | ![SkyMic Mac island paused](docs/images/mac-island-paused.png) |

## Install on the Mac

1. Download `SkyMic-0.4.1.pkg` from [Releases](https://github.com/claudes-world/skymic/releases) and open it. It is signed and notarized by Apple. Sound on the Mac stops for a few seconds, so end calls and recordings first.
2. Open **SkyMic** from Applications. If macOS asks for microphone access, click **Allow**. macOS asks this for apps that use a virtual audio device. SkyMic does not record the Mac's own microphone.
3. In your voice app, choose **SkyMic** as the microphone.

To remove the app and its audio driver, choose **Uninstall SkyMic…** in the SkyMic menu. Moving the app to the Trash leaves the driver installed.

## Features in 0.4.1

- **Background audio capture:** Runs on iPad and iPhone while you use other apps, and lets other apps keep playing sound.
- **Live Activity and Dynamic Island:** Shows live mic state and Mute controls on the Lock Screen on iPhone and iPad, and in the Dynamic Island on iPhone (iPad has no Dynamic Island).
- **Floating mute window:** Optional Picture-in-Picture badge over other apps showing `MIC ON` or `MUTED`. Closing the floating window (`×`) mutes your microphone while capture keeps running.
- **Mac island with mute:** A small floating panel near the Mac menu bar that never takes keyboard focus. Shows live level waves and lets you mute or unmute your iPad or iPhone right from your Mac.
- **Safe mute rules:** Every control sends an explicit Mute or Unmute action, never a toggle. Mute state stays saved across Stop and app restarts. If the Mac cannot confirm mute state, it shows `Mute unknown` with live audio waves.
- **SkyMic virtual audio driver or BlackHole 2ch:** The installer includes the `SkyMic` virtual audio driver. You can also build it from `Driver/`, or use an existing `BlackHole 2ch` installation. If both are installed, SkyMic uses `SkyMic` first and falls back to `BlackHole 2ch`. Your Mac's default audio devices stay untouched.
- **Uninstall from the menu:** **Uninstall SkyMic…** removes the app and the audio driver together (new in 0.4.1, installer version only).
- **Protocol v2:** Adds authenticated remote mute requests from the Mac. Both apps must run 0.4.0 or 0.4.1; an older 0.3.0 app and a newer app refuse to connect and show `Update SkyMic on both devices`.

## How it works

1. The iPad or iPhone app captures mono 48 kHz audio with a raw Core Audio unit (`VoiceProcessingIO` or `RemoteIO`) and keeps `AVAudioSession` in `.playAndRecord` with `.mixWithOthers`.
2. Both apps pair once over Tailscale TCP (default port `47611`) using a 12-symbol code and an ephemeral X25519 key exchange, storing a 32-byte shared key in Keychain.
3. Audio travels peer-to-peer over encrypted WebRTC (Opus mono speech, DTLS-SRTP) alongside a reliable ordered JSON control channel (`ctl`), restricted to your Tailscale IPv4 boundary.
4. The Mac app plays received audio only into `do.claude.skymic_UID` (`SkyMic`) or `BlackHole2ch_UID` (`BlackHole 2ch`), never into any default device.
5. When a network drop happens, SkyMic builds a fresh replacement link beside the old one and switches once fresh audio arrives.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [docs/AUDIO-ROUTE.md](docs/AUDIO-ROUTE.md), and [docs/PROTOCOL.md](docs/PROTOCOL.md) for details.

## Requirements

- **iPad or iPhone:** iPadOS 17.0 or iOS 17.0 and later.
- **Mac:** macOS 14.0 and later.
- **Tailscale:** Installed and connected on both devices on the same tailnet. The Mac app reads local Tailscale status from the `tailscale` CLI.
- **Mac audio driver:** Build the `SkyMic` driver from `Driver/` in this repository, or install [BlackHole 2ch](https://existential.audio/blackhole) separately.
- **To build from source:** Xcode 26 or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Python 3.

## Build from source

No signing setup or Apple Developer account is needed to run the package tests, build the driver, build unsigned installers, or build unsigned apps for macOS and the iOS Simulator.

### 1. Static checks, protocol vectors, and Swift packages

```bash
./scripts/check-rules.sh
python3 Tools/sigcheck/vectors.py | diff -u Tools/sigcheck/vectors.json -
python3 Tools/v1-interop-check.py

(cd Packages/MicLinkCore && swift test)
(cd Packages/MicOutput && swift test)
(cd Packages/MicLinkRTC && swift test)
(cd Tools/defaults-watch && swift test)
(cd Tools/tone-out && swift test)
```

`Packages/MicLinkRTC` fetches the pinned `LiveKitWebRTC` binary package (`150.7871.10`) through Swift Package Manager on first build. Live Tailscale tests in `MicLinkRTC` skip unless `MICLINK_TAILSCALE_IP` or `MICLINK_TWO_NODE_LISTEN` is set.

### 2. Build and test the SkyMic audio driver and Mac packages

Build the universal (`arm64` + `x86_64`) `SkyMic.driver` bundle (ad-hoc signed, without installing it on your Mac):

```bash
./Driver/build-driver.sh
```

Run the driver patch proofs (native macOS UBSan + Guard Malloc, iOS Simulator ASan + TSan, and broken-patch rejection) and installer build checks:

```bash
./Driver/tests/run-driver-proofs.sh
./scripts/tests/test-installer-build-checks.sh
```

To build unsigned (ad-hoc signed) `SkyMic-0.4.1.pkg` and `SkyMic-Uninstaller-0.4.1.pkg` locally:

```bash
VERSION=0.4.1 BUILD_NUMBER=1 ./scripts/build-mac-installer.sh
```

Or use `BlackHole 2ch` instead of building the driver: download it from [existential.audio/blackhole](https://existential.audio/blackhole) (or install the `blackhole-2ch` Homebrew cask).

### 3. Build and test the Mac app, iPad/iPhone app, and Live Activity widget

Generate `SkyMic.xcodeproj`:

```bash
xcodegen generate --spec project.yml
```

Build and test the Mac app (ad-hoc signed, no team required):

```bash
xcodebuild -project SkyMic.xcodeproj -scheme MicLinkMac -configuration Debug test
```

Build the iPad/iPhone app and embedded `SkyMicWidgets` extension for the iOS Simulator (unsigned):

```bash
xcodebuild -project SkyMic.xcodeproj -scheme iPadMic -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -DMICLINK_SIMULATOR_TONE' \
  build
```

To run the iPad/iPhone and Live Activity unit tests in the iOS Simulator, pass an available simulator UDID (from `xcrun simctl list devices available`):

```bash
xcodebuild -project SkyMic.xcodeproj -scheme iPadMic -configuration Debug \
  -destination "platform=iOS Simulator,id=$SIM_UDID" \
  CODE_SIGNING_ALLOWED=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -DMICLINK_SIMULATOR_TONE' \
  test
```

### Changing the bundle identifier prefix

All five targets in `project.yml` (`iPadMic`, `iPadMicWidgets`, `iPadMicTests`, `MicLinkMac`, `MicLinkMacTests`) derive their bundle identifiers from one setting under `settings.base`:

```yaml
BUNDLE_ID_PREFIX: do.claude
```

To sign and run on your own device with your Apple Developer team, change `BUNDLE_ID_PREFIX` to your own reverse-DNS prefix (for example `com.example`), set `DEVELOPMENT_TEAM`, and re-run `xcodegen generate --spec project.yml`.

## Pair and use

Make sure both your Mac and your iPad or iPhone run SkyMic **0.4.0** or **0.4.1**.

1. Open **SkyMic** on your Mac and click the menu bar icon.
2. Choose **Pair Device…**. SkyMic shows your Mac's Tailscale `IPv4:port` and a 12-symbol code valid for 10 minutes.
3. Open **SkyMic** on your iPad or iPhone and choose **Pair Mac**.
4. Paste the full line or type the Tailscale address and code. Confirm the address matches your Mac, then connect. (QR code scanning is not implemented yet.)
5. Tap **Start** on your iPad or iPhone while SkyMic is in the foreground. iOS requires foreground activation to start microphone capture.
6. In any Mac app, pick **SkyMic** (or **BlackHole 2ch** if using BlackHole) as the microphone input.

Notes on controls:

- **Mute** zeros audio samples on the iPad or iPhone before encoding while keeping the link alive. The mute state is saved across Stop and app restarts and applied before capture starts.
- **Mac island** stays near the Mac menu bar when **Show island** is on. Click **Mute** or **Unmute** without moving keyboard focus away from your active app.
- **Live Activity and Dynamic Island** show live status and a Mute/Unmute button on the Lock Screen (and Dynamic Island on iPhone). When Floating Control is on, an optional **Floating window** button opens SkyMic briefly to start Picture-in-Picture.
- **Floating Control** (optional Picture-in-Picture window) shows `MIC ON` or `MUTED` over other apps. Closing it (`×`) mutes the microphone while capture keeps running. Unmuting from the floating window waits briefly right after open, and requires two taps (`TAP AGAIN TO UNMUTE`) after an interruption, media reset, or window suspension. See [Apps/iPad/FloatingControl/README.md](Apps/iPad/FloatingControl/README.md).
- **Voice Processing** is off by default; turning it on enables echo cancellation with minimum ducking of other apps.
- **Bluetooth Microphone** is opt-in.
- Only one iPad or iPhone can pair with a Mac at a time. Pairing a new device replaces the previous one after key confirmation.

## Privacy

- **No server and no account.** Devices connect directly over your Tailscale network. No STUN or TURN server is used.
- **Nothing recorded.** SkyMic never writes audio to disk. A static check (`scripts/check-rules.sh`) blocks file-recording APIs in product code. Diagnostics stay in memory and omit Tailscale addresses, keys, codes, tags, and SDP.
- **Tailscale only.** TCP signalling binds to the Mac's Tailscale IPv4 address and verifies peer membership via `tailscale status --json`. WebRTC audio stays gated until DTLS connects with the authenticated certificate fingerprint and the selected UDP pair matches the Tailscale boundary.
- **Mac microphone permission.** The Mac app only plays audio into `SkyMic` or `BlackHole 2ch` and never captures your Mac's microphone. macOS asks for microphone access because virtual audio devices include a virtual input alongside their output.

## Known limits

See [docs/KNOWN-LIMITS.md](docs/KNOWN-LIMITS.md) for current implementation limits.

Internal Swift package and module names (`MicLinkCore`, `MicLinkRTC`, `MicLinkSignaling`, `MicAudio`, `MicOutput`) and domain labels (`MicLink-Pair-v1`, `MicLink-Sig-v1`) stay unchanged.

## License

SkyMic uses two licenses depending on the folder, because the Mac app ships alongside a virtual audio driver built from BlackHole (GPL-3.0). Nothing from `Apps/Mac/` or `Driver/` is used in the MIT-licensed folders.

| Folder | License |
| --- | --- |
| `Apps/Mac/`, `Driver/`, `scripts/build-mac-installer.sh`, `scripts/tests/` | [GPL-3.0-only](LICENSES/GPL-3.0-only.txt) ([Apps/Mac/LICENSE](Apps/Mac/LICENSE), [Driver/LICENSE](Driver/LICENSE)) |
| `Apps/iPad/`, `Apps/Shared/`, `Packages/`, `Tools/`, other `scripts/`, `docs/` | [MIT](LICENSES/MIT.txt) |
| Verbatim `Driver/BlackHole/` and adapted third-party files | Original license preserved (see [Driver/BlackHole/LICENSE](Driver/BlackHole/LICENSE), [NOTICE](NOTICE), [THIRD-PARTY.md](THIRD-PARTY.md), [LICENSES/Apache-2.0.txt](LICENSES/Apache-2.0.txt)) |

See [LICENSE](LICENSE), [NOTICE](NOTICE), and [THIRD-PARTY.md](THIRD-PARTY.md).
