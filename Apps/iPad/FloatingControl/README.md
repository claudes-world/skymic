# FloatingControl (SkyMic)

Self-contained Picture-in-Picture floating mute control built on `AVPictureInPictureController` and `AVSampleBufferDisplayLayer` (video-only, host timebase, zero audio, zero `AVAudioSession` interaction).

## Module Boundary & Interface

`FloatingControl` owns only the PiP lifecycle, video frame rendering, and PiP play/pause gating. It has no knowledge of audio capture, `AVAudioSession`, WebRTC, or `MicLinkCore`.

| Direction | API | Contract |
|---|---|---|
| Confirmed state in | `FloatingControlController.update(_ input: FloatingControlInput)` | Pushes **confirmed** capture state (`.on`, `.paused`, `.off`), confirmed `muted`, and normalized `inputLevel` (`0.0 ... 1.0`). Never call speculatively before the runner confirms. |
| Mute request out | `FloatingControlController.onMuteAction: ((FloatingMuteAction) -> Void)?` (and fallback `onRequestMuted: ((Bool) -> Void)?`) | Structured domain output (`.pause` = mute, `.play(twoTapConfirmed:)` = unmute). Every explicit local action — including already-muted Pause — is emitted in FIFO order without dropping or coalescing. |
| System & visibility events in | `notifyAudioInterruptionBegan()`, `notifyAudioInterruptionEnded()`, `notifyMediaServicesReset()`, `notifyExternalMute()`, `restorePersistedTwoTapRequirement(_:)`, `setAppInBackground(_:)` | Forward read-only audio-session notifications, app background visibility, persisted two-tap state, and external mutes (to disarm any active two-tap prompt). |
| Eligibility & status out | `windowStatus`, `playEligibility`, `isUnmuteArmed`, `requiresTwoTapUnmute`, `onWindowStatusChanged`, `onRequiresTwoTapUnmuteChanged` | Drive UI instructions from confirmed capture state and `playEligibility`; reconcile background level timers strictly on `.open`. |
| Session callback log | `onCallback: ((FloatingCallbackRecord) -> Void)?` | Structured callback kinds, monotonic timestamps, and app actions (no audio, no private data) for real-device diagnostics. |
| Inline host view | `FloatingControlHostView(controller:)` | Hosts the `AVSampleBufferDisplayLayer`-backed view required for inline and automatic PiP startup. |

## Connecting to `SenderEffectRunner` (SkyMic App)

In the SkyMic app, **all** local mute/unmute actions go through the serialized `SenderEffectRunner` (never mutating `SenderMachine` directly). Every Pause from the floating window mutes unconditionally on `runnerQueue` (advancing `muteOrder`); every Play carries the seen capture epoch, `muteOrder`, `captureInterruptionGeneration`, and two-tap confirmation so stale or unguarded unmutes are refused directly on `runnerQueue`.

### 1. Project Confirmed `SenderRunnerSnapshot` into `FloatingControlInput`

Push `floatingControl.update(...)` **immediately** from the runner's confirmed snapshot callback, ahead of any diagnostics or persistence work:

```swift
static func makeFloatingControlInput(from model: iPadSenderModel) -> FloatingControlInput {
    let captureState: FloatingCaptureState
    if !model.wanted {
        captureState = .off
    } else if model.isAudioPathActiveToMac {
        captureState = .on
    } else {
        captureState = .paused
    }
    return FloatingControlInput(
        captureState: captureState,
        muted: model.muted,
        inputLevel: model.isSending ? model.normalizedInputLevel : 0.0
    )
}
```

### 2. Route `onMuteAction` Through `SenderEffectRunner`

Forward **every** `onMuteAction` callback directly to the serialized runner in exact FIFO order without dropping unchanged values:

```swift
floatingControl.onMuteAction = { [weak self] action in
    guard let self else { return }
    let seenEpoch = self.lastRunnerSnapshot.machine.state.epoch
    let seenMuteOrder = self.lastRunnerSnapshot.muteOrder
    let seenInterruptionGen = self.lastRunnerSnapshot.captureInterruptionGeneration
    switch action {
    case .pause:
        // Every pause from the floating window mutes unconditionally.
        self.runner.setMute(true, origin: .floatingWindowPause)
    case let .play(twoTapConfirmed):
        self.runner.setMuteIfCurrentSession(
            expectedEpoch: seenEpoch,
            muted: false,
            expectedMuteOrder: seenMuteOrder,
            requireActiveAudioPath: true,
            origin: .floatingWindowPlay(
                twoTapConfirmed: twoTapConfirmed,
                knownCaptureInterruptionGeneration: seenInterruptionGen
            )
        )
    }
}
```

When an explicit external mute acts outside the floating window (such as the in-app Mute button), call `floatingControl.notifyExternalMute()` so any armed two-tap unmute prompt is disarmed immediately.

When the Floating Control option is switched off while the floating window is open, refuse Play immediately from the start of disable and keep the controller and its Pause callback connected until AVKit reports stop (or the controller is gone); if AVKit sends no Pause, preserve the mute state unchanged.

### 3. Handling Asynchronous Confirmation Races

When `SenderEffectRunner` processes events asynchronously on its serial queue, a user can tap **Play** (`setPlaying(true)`) and then **Pause** (`setPlaying(false)`) before the runner publishes the confirmed snapshot back through `update(_:)`:

1. `FloatingControlStateMachine` tracks `pendingRequestedMuted: Bool?` separately from `confirmedInput.muted`.
2. Play emits `.play(twoTapConfirmed:)` and leaves `confirmedInput.muted == true` (`MUTED`) until confirmed.
3. Pause always emits `.pause` at once — never suppressed against stale `confirmedInput.muted == true`.
4. `SenderEffectRunner` executes the unmute and mute in FIFO order on its serial queue, advances `muteOrder` on each accepted transition, applies capture mute, persists `(muted, requiresTwoTapUnmute)` before confirmation, and publishes the confirmed snapshot (`muted == true`).
5. `update(_:)` clears `pendingRequestedMuted` once confirmed state matches.

### 4. Persisted Mute Preference Across Stop and App Restart

Keeping a Boolean only in `SenderMachine`'s memory does **not** persist mute across app restart. The host must:

1. Persist authoritative `(muted, requiresTwoTapUnmute)` via `MuteStatePersisting` (`MuteStateStore`) directly from `runnerQueue` before publishing confirmation snapshots.
2. Restore that saved preference into `MachineState` before the first `Start`, and restore `requiresTwoTapUnmute` (unarmed) whenever the floating controller is created.
3. Preserve it across `Stop` (never clearing `muted = false` on Stop).
4. Apply `Effect.start(epoch, settings, muted: state.muted)` (`capture.muted = muted`) **before** starting capture so the user sees `Muted` right after `Start` and capture never leaks unmuted audio.

### 5. Pause Policy, Play/Unmute Guard & Two-Tap Arming

- **Unconditional immediate mute (`setPlaying(false)`):** Every Pause from the floating window mutes immediately in **every** state (running, paused, interrupted, off, suspended, starting, guarded, armed, disabling, or already muted) and always forwards `.pause`. Nothing ever unmutes by itself.
- **Closing the window:** Closing the window with its `X` sends an AVKit Pause and therefore leaves the microphone muted; capture keeps running and the app shows `Muted`. Ending the window without an AVKit Pause (for example returning to the app, stopping sending, or turning the option off when AVKit sends no Pause) leaves the mute state unchanged.
- **Post-open guard (1,500 ms):** After the window opens (`didStart`) — whether opened by the user or because the user left the app — Play is refused for **1,500 ms** (`FloatingControlStateMachine.postOpenUnmuteGuardNs`). Afterwards one Play is enough unless the two-tap rule below applies.
- **Two-tap unmute after interruption, media reset, or window suspension:**
  1. After an audio interruption, media services reset, or PiP suspension, the first permitted Play **only arms** (never unmutes alone).
  2. The window then renders `MUTED` with the high-contrast line **`TAP AGAIN TO UNMUTE`**.
  3. A second Play at least **300 ms** (`twoTapMinIntervalNs`) and at most **10 seconds** (`twoTapMaxIntervalNs`) after the first unmutes without needing to open the app.
  4. After 10 seconds, arming expires automatically back to plain `MUTED` and starts again from the beginning.
  5. Any new interruption, media reset, or suspension immediately takes the arming back.

### 6. Timers, Backpressure, Async Decode Failure & Playback Range Renewal

- **Background level polling:** Run only while in background, capture is `.running`, unmuted, and `floatingControl.windowStatus == .open`. Reconcile via `onWindowStatusChanged`: cancel immediately on `.suspended` or close, and refresh immediately on `.open`.
- **Bounded frame production & async decode failure:** `FloatingControlFrameRenderer` uses a `CVPixelBufferPool` with `kCVPixelBufferPoolAllocationThresholdKey` (`defaultMaxOutstandingBuffers = 8`, no standalone fallback). `FloatingControlController` checks `isReadyForMoreMediaData` before allocating and commits rendered-frame caches only after enqueue succeeds. On `didFailToDecodeNotification` or `requiresFlushToResumeDecoding`, it clears the displayed image (`flush(removingDisplayedImage: true)`) and both rendered-frame caches, retains the latest confirmed spec, retries with bounded backoff (`50 ms` to `1,000 ms`, preserved across repeated async failures), and pauses retries while the app is backgrounded with the floating window closed.
- **Finite 24-hour playback range:** `FloatingControlController` renews its 24-hour range 1 hour before expiry via `invalidatePlaybackState()`.

## Real-Device Coexistence Verification

Simulator unit tests verify state transitions, delegate contracts, bounded buffer allocation, and local `AVAudioSession` configuration invariance, but cannot verify real out-of-process iPadOS PiP startup, system audio-session arbitration, or external media coexistence. On a physical iPad with external audio playing:

1. Start capture, enable Floating Control, switch apps so PiP opens automatically, and confirm external audio continues cleanly.
2. Verify Mute works immediately in every state; verify Play is refused for 1,500 ms after open and unmutes after 1,500 ms.
3. Trigger a real call/Siri interruption or another app's video PiP (suspension); verify first Play shows `MUTED` + `TAP AGAIN TO UNMUTE` and a second Play (300 ms–10 s later) unmutes without opening the app.
4. Close PiP via `X`; confirm capture keeps running, the microphone is muted and stays muted, and inspect **Copy Results -> Floating window callbacks**.
