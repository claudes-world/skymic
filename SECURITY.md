# Security Policy

SkyMic is early software. It has not had an independent security audit. This file describes how SkyMic 0.4.0 works and what it does and does not protect against.

## Threat model

SkyMic sends live microphone audio from one paired iPad or iPhone to one Mac over a private Tailscale tailnet. There is no central server and no account.

### What SkyMic protects

- **Media and control encryption and authentication.** Audio uses WebRTC DTLS-SRTP. The `ctl` control channel uses DTLS-SCTP. Both sides generate fresh per-session certificates and exchange SHA-256 fingerprints inside HMAC-SHA256-authenticated SDP frames under the 256-bit pairing key. WebRTC verifies the remote DTLS certificate against that fingerprint before audio or control messages can flow.
- **Tailscale-only network boundary.**
  - The Mac TCP signalling listener binds to the local Tailscale IPv4 address and interface index from `tailscale status --json`. It refuses connections from addresses not listed as tailnet peers and fails closed if Tailscale is unavailable.
  - No STUN or TURN server is configured. Link-local addresses, TCP ICE candidates, and any-address gathering are disabled.
  - Local SDPs keep only a single IPv4 UDP `host` candidate on the signalling connection's local Tailscale address.
  - On the iPad or iPhone sender (the only side that sends microphone audio), every link starts gated closed. Capture audio stays blocked until the authenticated Answer is applied, ICE and DTLS connect, and the selected UDP candidate pair matches `host`/`udp` on both Tailscale IPv4 addresses, both SDP ports, and the recorded local interface index. Any mismatch or path loss closes the gate immediately.
  - On the Mac receiver, remote candidates are stripped from the Offer copy passed to WebRTC (after authenticating and validating the original Offer bytes) so non-Tailscale macOS interfaces have no remote endpoint to probe. The Mac accepts a selected pair only when the local candidate is `host`/`udp` on its Tailscale IPv4 address, Answer port, and verified interface index; the remote candidate is `prflx`/`udp` (redacted address) or `host`/`udp` with the exact Offer port; and DTLS connects with the Offer's SHA-256 certificate fingerprint.
- **Credential lifecycle and revocation.** Pairing keys (32 bytes) live in Apple Keychain and stay out of logs, UI models, and diagnostics. Only one iPad or iPhone is paired at a time. Removing or replacing a device invalidates the old key synchronously, closes active links, and sends an authenticated `bye("revoked")` over `ctl` that halts the sender without erasing its stored pairing until the user re-pairs.
- **Remote mute safety (protocol v2).** The iPad or iPhone remains the sole owner of mute state and owns a monotonic `muteRev` counter. Remote mute requests travel only over the DTLS-authenticated `ctl` channel. Every control sends an explicit Mute or Unmute value, never a toggle. Unmute requests carry the Mac's last seen `muteRev` and are refused if the iPad or iPhone already changed mute. A Mute request is always accepted. If confirmation times out, control expires, or audio arrives while muted, the Mac shows `"Mute unknown"` instead of guessing.
- **No audio written to disk.** Product code never records or saves audio files. Diagnostics hold sanitized state names and counters in memory only. Debug control sockets and simulator tone sources are excluded from Release builds in `project.yml`.
- **Widget privacy boundary.** The Live Activity widget extension (`SkyMicWidgets`) uses no App Group, makes no network connections, holds no pairing secrets, and omits the paired Mac name and Tailscale address from Live Activity content.
- **Mac installer and uninstaller safety.** `SkyMic.app` contains no privileged helper. The privileged helper (`skymic-pkg-helper`) is packaged only inside `.pkg` scripts. Before stopping the app or modifying files, it validates `/Applications`, `/Library/Audio/Plug-Ins/HAL`, and target bundles using `O_NOFOLLOW | O_NONBLOCK` descriptors: real directories only, trusted owner (`root` for `SkyMic.driver`; `root` or `admin` for `SkyMic.app`), regular `Info.plist`, exact SkyMic bundle ID, and single filesystem volume. Removal quarantines the bundle into a private `0700` root folder, verifies matching `(st_dev, st_ino)`, and deletes by descriptor. Downgrades over newer versions are refused.

### Explicit limitations and non-guarantees

- **Pairing is not a PAKE.** Pairing derives the shared key with X25519 and HKDF-SHA256 salted with the 12-symbol code (`0123456789ABCDEFGHJKMNPQRSTVWXYZ`, 60 bits of entropy). It confirms the code with HMAC tags over the transcript, but does not prevent an active on-path attacker inside the tailnet from running an offline dictionary search. Mitigations: Tailscale WireGuard encrypts transport between tailnet nodes, pairing codes expire after 10 minutes, the user confirms the Mac's Tailscale address before connecting, and the Mac enforces failed-proof limits (5 per source IP, 20 total per code).
- **TCP signalling is authenticated, not separately encrypted.** Signalling frames (Hello, Challenge, Offer, Answer, Reject) rely on Tailscale WireGuard for confidentiality and on HMAC-SHA256 for integrity and peer authentication. Someone able to inspect plaintext inside the tailnet tunnel could see SDP lines, but cannot decrypt or forge DTLS-SRTP media or `ctl` messages without breaking DTLS or possessing the pairing key.
- **macOS `prflx` IP redaction.** The pinned WebRTC binary (`LiveKitWebRTC` 150.7871.10) redacts remote IP addresses on `prflx` candidates. When the Mac accepts a `prflx` remote candidate, it enforces the Offer's exact UDP port and DTLS SHA-256 certificate fingerprint rather than reading back the remote IP from WebRTC. The iPad or iPhone sender still verifies both Tailscale IPv4 addresses and ports before un-gating microphone capture.
- **Compromised endpoint.** SkyMic does not protect against malware running with user privileges on the iPad, iPhone, or Mac itself.

## Reporting a vulnerability

Do not open a public GitHub issue for security vulnerabilities.

Report vulnerabilities using **GitHub Private Vulnerability Reporting** on this repository's **Security** tab (**Report a vulnerability**).

Please include:

- The affected package, app, driver component, or protocol step.
- Steps to reproduce or a proof of concept.
- The security impact and any suggested fix.
