# Known limits of SkyMic (0.4.1)

## Mac sound output (`Packages/MicOutput`)

1. **Remaining state updates outside `reconcileOnControlQueue`.**
   Synchronous caller command acceptance and some control-queue result handlers update phase, metadata, or `.running` publication directly rather than routing every update through `reconcileOnControlQueue`. Kept as-is to keep the change small while preserving synchronous `state` and token ordering.
2. **System-listener callbacks have no registration epoch.**
   A late `coreaudiod` system-listener callback delivered after reinstallation can trigger an extra teardown and recovery cycle. `CoreAudioOutputBackend` unregisters prior blocks on reinstall, and receiver backoff recovers cleanly.
3. **Stress-test ledger caveats.**
   In `BlackHoleOutputStressTests`, concurrent device probes share control-queue attribution and `pendingDeliveredServiceRestarts` counts restarts at mutation prep rather than callback execution. This affects the stress harness only; deterministic unit tests check the exact races directly.
4. **Silent capability change on an already-running SkyMic device.**
   Once Mac output is running on `SkyMic`, the 5-second periodic device check pauses (it stays active while running on the `BlackHole 2ch` fallback so `SkyMic` is picked up when it returns). If the running `SkyMic` device changes capabilities without a Core Audio notification, SkyMic notices on the next device/stream event or restart.

## Virtual audio driver and Mac packaging (`Driver/`, `scripts/build-mac-installer.sh`)

1. **Intra-stream ring gap behavior matches upstream BlackHole.**
   While one stream stays continuously running without a full stop/start, `BlackHole_DoIOOperation` tracks only `gLastOutputSampleTime`, not per-interval validity across missed writes. Patch `0007-reset-ring-state-and-lock-stop-check.patch` resets `gLastOutputSampleTime` and `gIsBufferClear` on first `StartIO` and last `StopIO`, and checks `StopIO` underflow under `gPlugIn_StateMutex`. Keeping intra-stream tracking as in upstream keeps our patches small and close to BlackHole.
2. **Intel and macOS 14 hardware not yet run.**
   The Mac installer is signed and notarized. The iPad and iPhone app is not on the App Store yet. Runtime tests have run on Apple Silicon; Intel (`x86_64`) and macOS 14 hardware have not been tested directly yet. `scripts/build-mac-installer.sh` checks universal `arm64 + x86_64` slices and minimum macOS 14.0 on every shipped Mach-O binary via `lipo` and `vtool`.
3. **macOS Core Audio plug-in list overload (`AirPlayXPCHelper`).**
   On some macOS versions, restarting `coreaudiod` causes Apple's `/usr/libexec/AirPlayXPCHelper` to double its plug-in registrations in `kAudioHardwarePropertyPlugInList` until reboot. At high counts, `coreaudiod` can saturate CPU and slow new Core Audio clients. The installer never touches `AirPlayXPCHelper` or other Apple services. Instead, `skymic-pkg-helper` checks `kAudioHardwarePropertyPlugInList`: at `200` or more plug-ins, it logs `"macOS audio is overloaded by another system service. Restart your Mac to finish."` and succeeds only if installed bundle versions and executable SHA-256 hashes match the package. `SkyMic.app` also checks the plug-in list at startup and on output-start failure, showing `"macOS audio is overloaded. Restart your Mac."` at `>= 200` entries.

4. **Moving `SkyMic.app` to the Trash leaves the audio driver installed.**
   Choose **Uninstall SkyMic…** in the SkyMic menu instead, or run `SkyMic-Uninstaller-<version>.pkg`. Both remove the app and the driver. The menu item appears only in an app installed in `/Applications` by the installer.

## Connection (`MicLinkSignaling`)

- **Peer disconnect during stalled peer-miss refresh.**
  If a peer closes TCP while waiting on a stalled Tailscale peer-miss identity refresh (`SignalingListener.driveConnection`), the pending slot stays occupied until the 5-second refresh deadline rather than freeing immediately on FIN.

## Audio route (`MicLinkRTC`)

- **Periodic verification commits on RT workers.**
  Pure audio frame loops and physical Core Audio callbacks perform zero heap allocations or frees. Periodic verification commits (`submitAuthEvidence`, every 250 ms) run on the worker thread outside the physical callbacks and take short uncontended locks with small reply cleanup overhead.
- **Debug timing attribution across a route switch.**
  In debug-only reconnect timing measurements (`PlayoutRouter` / `OutputSampleAnalyzer`), a Core Audio render callback spanning a live `A -> B` switch can credit boundary samples to the adjacent route generation. This affects debug test tools only, not product audio routing.

## iPad and iPhone app (`Apps/iPad`)

- **Crash at the exact moment of a Mute tap.**
  If the app crashes in the instant a Mute tap is queued before `SenderEffectRunner` writes it to disk, relaunch restores the prior saved mute state. SkyMic never starts sending on relaunch without a tap on Start, and mute state is visible beside Start.
- **No QR code scanning yet.**
  Pairing uses pasted or typed Tailscale address and 12-symbol code; camera QR scanning is not implemented yet.

## Live Activity and Dynamic Island (`Apps/iPad/LiveActivity`, `Apps/iPad/Widgets`)

1. **Killed or crashed app leaves the last display up to 15 minutes.**
   If iOS kills or crashes SkyMic without running normal teardown, the Live Activity stays until its 15-minute freshness deadline expires, then switches to `"Live Controls Unavailable"` with an `"Open SkyMic"` link. Reopening SkyMic ends leftover activities immediately.
2. **Eight-hour background ceiling and update budget.**
   ActivityKit ends an individual Live Activity after 8 hours in the background; audio capture keeps running and returning to SkyMic starts a fresh activity. After 120 waveform updates on one activity, waves switch to the session elapsed timer. From 200 updates onward, non-critical text changes wait for the next muted/live/stopped change or 12-minute freshness renewal.
3. **Floating window button needs foreground and device support.**
   Tapping `"Floating window"` from the Dynamic Island or Lock Screen opens SkyMic briefly because iOS requires an active app to start Picture-in-Picture. The button appears only when Floating Control is on and the device supports Picture-in-Picture.
