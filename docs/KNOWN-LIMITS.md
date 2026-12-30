# Known limits of SkyMic

# Mac sound output (`Packages/MicOutput`)

## 1. Remaining state mutations outside `reconcileOnControlQueue`
- **Effect:** Synchronous caller command acceptance and some control-queue result handlers still update phase, metadata, or `.running` publication directly rather than routing every decision solely through `reconcileOnControlQueue`.
- **Reason:** Kept as-is to avoid a structural rebuild while preserving the synchronous public `state` and token-ordering contract intact.

## 2. System-listener callbacks have no registration epoch
- **Effect:** A delayed `coreaudiod` system-listener callback delivered after reinstallation can be accepted as current and trigger an extra teardown/recovery cycle.
- **Reason:** Kept small without altering the backend listener protocol; `CoreAudioOutputBackend` unregisters prior blocks on reinstall and any extra teardown recovers via receiver backoff and the render watchdog.

## 3. Stress ledger attributes concurrent probe observations loosely
- **Effect:** In `BlackHoleOutputStressTests`, concurrent `findDevice`/`isDeviceAlive` probes share control-queue attribution and the `replacedEarlierChosen` fallback can admit a superseded probe observation as evidence.
- **Reason:** Test-harness-only debt with no product impact; deterministic gated unit tests directly cover the affected loss/return races.

## 4. Stress ledger counts service-restart delivery before callback execution
- **Effect:** In `BlackHoleOutputStressTests`, `pendingDeliveredServiceRestarts` increments during mutation preparation rather than at event acceptance, so an overlapping listener install can be credited to an undelivered restart.
- **Reason:** Test-harness-only debt; generation-tracked system-listener reinstallation and its gated regression verify actual restart reinstall ordering directly.

# Connection (`MicLinkSignaling`)

## Signalling: peer disconnect during stalled peer-miss refresh
- **Effect:** If a peer sends TCP FIN while waiting on a stalled Tailscale peer-miss identity refresh (`SignalingListener.driveConnection`), the pending slot and refresh subscriber stay occupied until the 5-second refresh deadline rather than detaching immediately on FIN.
- **Reason:** Peer-miss identity validation runs before socket startup and disconnect observation, and the wait is strictly bounded by the 5-second continuous-clock deadline.

# iPad / iPhone app (`Apps/iPad`)

- **Crash at the exact moment of a Mute tap:** If the app crashes in the instant a Mute tap is queued before `SenderEffectRunner` persists it, relaunch restores the prior saved mute state; accepted without a crash marker because SkyMic never starts sending on relaunch without a deliberate tap on Start and the mute state is visible beside Start.
