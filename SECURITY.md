# Security Policy

SkyMic is early software. It has not had an independent security audit, and known defects are still being fixed. This file describes how it is designed to work.

## Threat model

SkyMic is designed to carry live microphone audio from one paired iPad or iPhone to one Mac over a private Tailscale tailnet, with no central server.

### What SkyMic protects

- **Media and control confidentiality and integrity.** Audio uses WebRTC DTLS-SRTP and the `ctl` data channel uses DTLS-SCTP. Both sides generate fresh per-session certificates and exchange their SHA-256 fingerprints inside HMAC-SHA256-authenticated SDP frames under the 256-bit pairing key. WebRTC verifies the remote DTLS certificate against the authenticated fingerprint before data or audio can flow.
- **Network boundary enforcement (Tailscale only).**
  - The Mac TCP signalling listener binds to the local Tailscale IPv4 address and interface index reported by `tailscale status --json` and refuses connections from addresses not listed as tailnet peers. It fails closed if Tailscale is unavailable.
  - No STUN or TURN server is configured. Link-local addresses, TCP ICE candidates, and any-address gathering are disabled.
  - Local SDPs are filtered to a single IPv4 UDP `host` candidate on the signalling connection's local Tailscale address.
  - On the iPad sender (the only side that transmits microphone audio), every link starts gated closed. Capture audio is gated off until the authenticated Answer is applied, ICE and DTLS connect, and the selected UDP candidate pair positively matches `host`/`udp` on both the local and remote Tailscale IPv4 addresses, both SDP ports, and the recorded local interface index. Any mismatch or path loss closes the gate immediately.
  - On the Mac receiver, all remote candidates are stripped from the Offer copy passed to WebRTC (after authenticating and validating the original Offer bytes) so un-maskable macOS interfaces (such as `en0`) have no remote endpoint to probe. The Mac accepts a selected pair only if the local candidate is `host`/`udp` on its Tailscale IPv4 address, Answer port, and verified interface index; the remote candidate is either `prflx`/`udp` (redacted address) or `host`/`udp` with the exact Offer port; and DTLS connects with the Offer's SHA-256 certificate fingerprint.
- **Credential lifecycle and revocation.** Pairing keys (32 bytes) are stored in Apple Keychain and excluded from logs, UI models, and diagnostics. Only one active paired device is allowed at a time. Removing or replacing a device invalidates the old credential synchronously, closes active links, and sends an authenticated `bye("revoked")` over `ctl` that halts the sender immediately without erasing the sender's stored pairing until the user chooses to re-pair.
- **No audio persistence.** Product code never records or writes audio to disk. Diagnostics hold sanitized state names and counters in memory only. Debug-only local Unix control sockets and simulator tone sources are excluded from Release builds in `project.yml`.

### Explicit limitations and non-guarantees

- **Pairing is not a PAKE.** Pairing derives the shared key via X25519 plus HKDF-SHA256 salted with the 12-symbol code (`0123456789ABCDEFGHJKMNPQRSTVWXYZ`, 60 bits of entropy). It confirms the code with HMAC tags over the transcript, but does not provide PAKE protection against an active on-path impostor inside the tailnet attempting an offline dictionary search. Mitigations: Tailscale WireGuard encrypts the transport between tailnet nodes, pairing codes expire after 10 minutes, the user confirms the Mac's Tailscale address before connecting, and the Mac enforces failed-proof limits (5 per source IP, 20 total per code).
- **TCP signalling is authenticated, not separately encrypted.** Signalling frames (Hello, Challenge, Offer, Answer, Reject) rely on Tailscale's WireGuard layer for confidentiality and on HMAC-SHA256 for integrity and peer authentication. Anyone able to read inside the tailnet tunnel could see SDP lines (including ICE credentials), but cannot decrypt or forge DTLS-SRTP media or `ctl` messages without breaking DTLS or possessing the pairing key.
- **macOS `prflx` IP redaction.** The pinned WebRTC binary (`LiveKitWebRTC` 150.7871.10) redacts remote IP addresses on `prflx` candidates. When the Mac receiver accepts a `prflx` remote candidate, it enforces the Offer's exact UDP port and the Offer's DTLS SHA-256 certificate fingerprint, rather than reading back the remote IP from WebRTC. The iPad sender still positively verifies both Tailscale IPv4 addresses and ports before un-gating microphone capture.
- **Compromised endpoint.** SkyMic does not protect against malware running with user privileges on the iPad, iPhone, or Mac itself.

## Reporting a vulnerability

Do not open a public GitHub issue for security vulnerabilities.

Report vulnerabilities using **GitHub Private Vulnerability Reporting** on this repository's **Security** tab (**Report a vulnerability**).

Please include:

- The affected package, app, or protocol step.
- Steps to reproduce or a proof of concept.
- The security impact and any suggested fix.
