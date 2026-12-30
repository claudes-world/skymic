## Signalling: peer disconnect during stalled peer-miss refresh
- **Effect:** If a peer sends TCP FIN while waiting on a stalled Tailscale peer-miss identity refresh (`SignalingListener.driveConnection`), the pending slot and refresh subscriber stay occupied until the 5-second refresh deadline rather than detaching immediately on FIN.
- **Reason:** Deferred from the final pre-merge SkyMic signalling pass because peer-miss identity validation runs before socket startup and disconnect observation, and the wait is strictly bounded by the 5-second continuous-clock deadline.
