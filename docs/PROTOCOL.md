# SkyMic Wire Protocol (v2)

This document specifies the pairing, session signalling, SDP boundary, control channel, remote mute, and liveness rules in SkyMic 0.4.0 and 0.4.1 (`Packages/MicLinkCore` and `Packages/MicLinkRTC`).

Notation:

- `I` is the initiator (iPad or iPhone sender).
- `R` is the responder (Mac receiver).
- `|` denotes byte concatenation.
- All integers are unsigned big-endian (`u16`, `u32`).
- `LP(x) = u16(len(x)) | x`.
- Quoted ASCII constants have no NUL terminator.
- `H(x) = SHA-256(x)`.
- `M(key, data) = HMAC-SHA256(key, data)` (full 32 bytes).
- `Extract(salt, ikm) = M(salt, ikm)` (HKDF-SHA256 Extract).
- `E(key, info) = M(key, info | 0x01)` (32-byte HKDF-SHA256 Expand).

Protocol domain labels (`"MicLink-Pair-v1"`, `"MicLink-Sig-v1"`) are wire constants and stay unchanged. Session and control messages use protocol version **2** (`Hello` version byte `0x02`, `ctl` JSON `"v": 2`). Both devices must run SkyMic 0.4.0.

## 1. TCP framing and connection limits

Signalling and pairing run over Tailscale TCP (default port `47611`, configurable `1...65535`). Each TCP stream carries at most one exchange and closes after its terminal frame.

Frame layout (`FrameCodec.swift`):

```text
u32(length) | u8(type) | body
```

- `length` counts `type` plus `body`: `1 <= length <= 65536`.
- Unknown frame types, unsupported version bytes, truncated or oversized frames, duplicate frames, wrong-direction frames, invalid UTF-8, invalid enum values, and trailing body bytes are rejected before dispatch.
- Every frame wait arms a `5000 ms` timeout (`Timing.frameWaitTimeoutMs`) and closes the stream on expiry even after partial reads.
- Listener pending-connection limits: at most `8` total pending connections (`Timing.maxPendingConnections`) and `4` per source IP (`Timing.maxPendingConnectionsPerSource`). Excess connections close immediately.
- Authentication tags are verified in constant time over the exact received wire bytes before SDP parsing.

## 2. Identities, sessions, and pairing codes

- **Device ID (`idI`, `idR`):** Persistent random 16-byte identifier per installation.
- **Session ID (`session`):** Fresh RFC 9562 UUIDv4 in network byte order (16 bytes) per link attempt.
- **Nonces (`nI`, `nR`, `C`, `S`):** Fresh 16 bytes from system CSPRNG per exchange.
- **Names (`nameI`, `nameR`):** `1...64` UTF-8 bytes, never normalized.
- **Pairing code (`code12`):** 12 ASCII symbols drawn from Crockford Base32 `0123456789ABCDEFGHJKMNPQRSTVWXYZ` (60 bits of entropy), displayed as `XXXX-XXXX-XXXX`.
- **Paste / typed format:** `IPv4:port XXXX-XXXX-XXXX`. When typing, `:port` may be omitted (defaults to `47611`). The address must be canonical dotted-decimal Tailscale IPv4 in `100.64.0.0/10` (no leading zeros, whitespace, or IPv6). When normalizing a code, non-ASCII characters are rejected before folding case; ASCII spaces and hyphens are stripped, letters uppercased, `O` mapped to `0`, and `I`/`L` mapped to `1`.

## 3. Pairing exchange (`0x01`–`0x05`, `0x0F`)

`epkI` and `epkR` are 32-byte raw X25519 public keys (RFC 7748 little-endian) of fresh ephemeral key pairs. Pairing version byte remains `0x01`.

```text
A = idI | LP(nameI) | epkI | nI
B = idR | LP(nameR) | epkR | nR

0x01  I -> R  PairInit      0x01 | A
0x02  R -> I  PairResp      B
0x03  I -> R  PairConfirmI  tagI
0x04  R -> I  PairConfirmR  tagR | tagKR
0x05  I -> R  PairDone      tagKI
0x0F  R -> I  PairReject    reason
```

`PairReject` reason codes (1 byte): `1` busy, `2` expired or no active code, `3` failed proof, `4` storage failure. `PairReject` may replace `PairResp` or `PairConfirmR`.

### Pairing key schedule (`PairingMessages.swift`)

```text
P     = LP("MicLink-Pair-v1")
Z     = X25519(own_secret, peer_epk)       # reject all-zero shared secret
TH    = H(P | "I" | A | "R" | B)
PRK   = Extract(H(P | code12), Z)
KcI   = E(PRK, "confirm I" | TH)
KcR   = E(PRK, "confirm R" | TH)
K     = E(PRK, "pairing key" | TH)
tagI  = M(KcI, TH)
tagR  = M(KcR, TH | tagI)
tagKR = M(K, "key R" | TH)
tagKI = M(K, "key I" | TH)
```

### Pairing state and atomicity rules

- `R` admits at most one pairing exchange at a time (`Timing.maxConcurrentPairingExchanges = 1`). A `busy` reply leaves the active code intact.
- Codes expire `600,000 ms` (10 minutes) after issue (`Timing.pairingCodeLifetimeMs`), or immediately on cancel, regeneration, or sleep.
- `R` sends no code-derived proof before verifying `tagI`. Failed proofs are counted per code: ignore a source after `5` failures (`Timing.maxPairingFailuresPerSource`), void the code after `20` total failures (`Timing.maxPairingFailuresTotal`).
- After verifying `tagI`, `R` stages a separate pending `PeerRecord` (fresh local revision UUID, `10 min` expiry) and consumes the code before sending `PairConfirmR`. Storage failure replies `PairReject(4)` and leaves existing records and the code intact.
- `I` verifies `tagR` and `tagKR`, then saves `K` and the confirmed endpoint (delivering `.credential(active:)` synchronously to halt any old session) before sending `PairDone`.
- `R` promotes the unexpired pending record to active on verified `PairDone` or on the first authenticated `Offer` under that pending revision. Promotion replaces the previous active record and invalidates links under the old revision.

## 4. Session exchange (`0x10`–`0x14`, `0x1F`)

Session `Hello` carries protocol version **`0x02`** in SkyMic 0.4.0 and 0.4.1.

```text
10 (0x10)  I -> R  Hello        0x02 | idI | C
11 (0x11)  R -> I  Challenge    idR | S
12 (0x12)  I -> R  Offer        session | LP(sdp) | tag
13 (0x13)  R -> I  Answer       session | LP(sdp) | tag
14 (0x14)  R -> I  Reject       session | reason | tag
1F (0x1F)  R -> I  RejectPlain  reason
```

- `Reject` (signed) reason codes: `4` busy, `7` no usable candidate, `8` internal error.
- `RejectPlain` (unsigned, advisory) reason codes: `1` not recognised, `2` unsupported version, `4` busy. May replace `Challenge` or the final `R` reply. `RejectPlain` never erases stored credentials.
- Version mismatch: a 0.4.0 receiver receiving `Hello` version `0x01` (or a 0.3.0 receiver receiving `0x02`) replies `RejectPlain(2)`. Both 0.4.0 apps surface `"Update SkyMic on both devices"`.
- `sdp` is exact non-empty UTF-8 (preserving line endings), maximum `65,485` bytes (`65536 - 1 - 16 - 2 - 32`).

### Session authentication schedule (`SessionMessages.swift`)

```text
L   = "MicLink-Sig-v1"
D   = Extract(L, K)
KIR = E(D, "I to R")
KRI = E(D, "R to I")
tag = M(Kdir, LP(L) | dir | type | idI | idR | C | S | prev | bodyWithoutTag)
```

- `Offer`: `Kdir = KIR`, `dir = "I"`, `type = 0x12`, `prev = 32 zero bytes`, `bodyWithoutTag = session | LP(sdp)`.
- `Answer`: `Kdir = KRI`, `dir = "R"`, `type = 0x13`, `prev = H(Offer body including tag)`, `bodyWithoutTag = session | LP(sdp)`.
- `Reject`: `Kdir = KRI`, `dir = "R"`, `type = 0x14`, `prev = H(Offer body including tag)`, `bodyWithoutTag = session | reason`.
- `Challenge` nonces are single-use. On a bad authentication tag, the peer closes silently.
- At `Hello`, `R` snapshots eligible revisions for `idI` (active and unexpired pending on same-ID re-pairing) and requires one matching key at `Offer`, rechecking the matched revision at promotion, admission, answer commit, and playout selection.
- An authenticated `Offer` from the same peer under the active revision with a new `session` replaces an unverified staged link that has carried no audio; otherwise an occupied staged slot or duplicate session receives signed `Reject(4)`.

## 5. Worked test vectors and v1/v2 interop check

Run the independent Python vector generator and compare against the committed golden vectors (which include `Hello` version byte `0x02`):

```bash
python3 Tools/sigcheck/vectors.py | diff -u Tools/sigcheck/vectors.json -
```

Run the bidirectional protocol v1 (`0.3.0`) vs v2 (`0.4.0`) rejection check:

```bash
python3 Tools/v1-interop-check.py
```

Inputs for `vectors.json`: `skI = 00..1f`, `skR = 20..3f`, `idI = 40..4f`, `idR = 50..5f`, `nI = 60..6f`, `nR = 70..7f`, `nameI = "iPad"`, `nameR = "Mac"`, `code = "0123456789AB"`, `C = 80..8f`, `S = 90..9f`, `session = 00112233-4455-4677-8899-aabbccddeeff`, `sdp = "v=0\r\ns=-\r\n"`.

| Field | Hex value |
| --- | --- |
| `Z` | `9663aa1da97e848a914a436d04163dfbb89178f107f1b5b77ed3854203382854` |
| `TH` | `3eee752c86e614aa6a724100c2d7000acc1bd76ea02d050fbedf13a4d6329bdd` |
| `PRK` | `6b7290dff3cf0950c6f3ad50d30ac41328e20bd4837983f4a750a33c69271885` |
| `KcI` | `0d4a67b281b8bc7d3d7955190373d2ef08f1b3973257e30933aa693779795f74` |
| `KcR` | `8534eb2c4dd087bdabee8ea3844e0f6642b6eb627f731e000c334abf95aa7864` |
| `K` | `01126d87b90fec79566889c63d203609575dc8d5637dde8109ea9e81f68850e7` |
| `KIR` | `b96f04f575e2cfed89c0ceb5c1b189d8c737f0497ab5dbac60c4062e9b725ade` |
| `offerTag` | `58f1a5905c94e9c3d5c4603a254b85583eb61d8994f21b81728df4aa19d7b6e8` |

`Packages/MicLinkCore/Tests/MicLinkCoreTests/Signal/VectorsTests.swift` asserts byte-for-byte agreement in Swift.

## 6. WebRTC SDP and network boundary rules

- **Transport layout:** Full gathering (no trickle ICE), empty ICE server list, single bundled transport (`audio` + `application` data channel), `a=rtcp-mux`, sender `a=sendonly`, receiver `a=recvonly`, fresh DTLS SHA-256 certificate fingerprints.
- **SDP filtering (`SDPProcessor.swift`):** Local SDPs keep only IPv4 UDP `host` candidates matching the TCP signalling connection's local Tailscale address, align `c=IN IP4` and `m=` ports, omit `a=altc:`/`a=remote-candidates:`, and append `a=end-of-candidates`. Remote SDPs are validated after HMAC verification and before `setRemoteDescription`: any foreign, unresolved, or non-conforming candidate or missing SHA-256 fingerprint is rejected.
- **Receiver remote-candidate stripping:** After validating the Offer bytes unchanged, the Mac receiver passes a candidate-stripped copy of the Offer to `setRemoteDescription` so non-Tailscale macOS interfaces have no remote endpoint to probe. The Mac learns the sender as a `prflx` candidate on its Tailscale `utun` UDP socket when the sender's STUN Binding Request arrives.
- **Selected-pair verification (`RTCStatisticsSnapshot.swift`):**
  - **Sender (iPad/iPhone):** Local and remote candidates must both be `host`/`udp`, matching expected local and remote Tailscale IPv4 addresses, Offer/Answer ports, local interface index, and remote DTLS SHA-256 fingerprint. `prflx` or redacted addresses are never accepted on the sender.
  - **Receiver (Mac):** Local candidate must be `host`/`udp` matching the Mac's Tailscale IPv4, Answer port, and local interface index; remote candidate must be `udp` with the Offer BUNDLE-tag port and either `prflx` (redacted address `""` or `redacted-ip.invalid`, or exact remote Tailscale IPv4 if present) or `host` with the exact remote Tailscale IPv4; remote DTLS certificate SHA-256 must match the Offer's fingerprint.
  - Any confirmed selected-pair mismatch closes the link immediately.

## 7. Control channel (`ctl`, protocol v2)

`I` creates one reliable, ordered, in-band SCTP data channel labeled `"ctl"` with an empty subprotocol (`""`). Messages are UTF-8 JSON objects `<= 512` bytes without BOM, with unique keys, no extra fields, `"v": 2`, and unsigned 64-bit decimal integers (`ControlCodec.swift`). Wrong version (`v != 2`), wrong direction, `seq == 0`, `id == 0`, unknown types, or malformed fields close the link. Stale sequence numbers are dropped.

### Schemas

Sender state (`I -> R`, on open, on change, and every `1000 ms`, 7 fields):

```json
{"v":2,"t":"state","seq":1,"ack":0,"capture":"running","muted":false,"muteRev":0}
```

Valid `capture` wire values: `off`, `starting`, `running`, `recovering`, `interrupted`, `noInputAvailable`, `microphoneCoveredOrMuted`, `needsForeground`, `needsUserStart`, `permissionDenied`, `hardwareFailure`. `muteRev` is the sender's monotonic mute revision counter (starts at `0` on process launch and increments on every accepted local or remote mute action).

Remote mute request (`R -> I`, 6 fields, new in v2):

```json
{"v":2,"t":"mute","seq":3,"id":1,"muted":true,"muteRev":0}
```

- `id` is a monotonic per-link request counter (`>= 1`).
- `muted` is the explicit target mute value (`true` to Mute, `false` to Unmute).
- `muteRev` is the last `muteRev` observed by the Mac from the iPad or iPhone.

Receiver health (`R -> I`, on open, on selection/output change, and every `500 ms`):

```json
{"v":2,"t":"health","seq":1,"ack":0,"rx":0,"selected":false,"output":false}
```

`rx` counts cumulative newly received authenticated audio RTP packets on this link (excluding duplicates, control, padding, and concealment). A decreasing `rx` closes the link.

Graceful close (`I <-> R`, best-effort):

```json
{"v":2,"t":"bye","seq":2,"reason":"stop"}
```

Allowed reasons: `I` sends `"stop"` or `"close"`; `R` sends `"sleep"`, `"revoked"`, or `"close"`.

Debug-only timing probes (`ping` `I -> R`, `pong` `R -> I`, disabled in normal production channels unless enabled in test/debug harnesses):

```json
{"v":2,"t":"ping","seq":3,"ns":123}
{"v":2,"t":"pong","seq":3,"ns":123}
```

### Remote mute rules (`SenderMachine`, `ReceiverMachine`)

- **Sender authority:** The iPad or iPhone owns mute state and `muteRev`. Requests on a non-active, old, closed, or wrong-revision link do nothing. Duplicate or out-of-order `id <= lastMuteRequestID` do nothing.
- **MUTE exception and revision check:** For a fresh `id > lastMuteRequestID` on the active link, a request with `muted: true` (Mute) is always accepted regardless of `muteRev`. A request with `muted: false` (Unmute) is accepted only if `muteRev == state.muteRevision` and capture/output allow unmuting; otherwise it is refused and immediately answered with a fresh `state` snapshot. Every accepted mute action increments `muteRev`, persists mute state before confirmation, and sends a fresh `state` snapshot on open links.
- **Receiver confirmation and `"Mute unknown"`:** The Mac sends `mute` without mutating `active.muted` locally and arms a `3000 ms` confirmation timer (`Timing.receiverMuteConfirmTimeoutMs`). A fresh verified `state` snapshot with `muteRev > baseMuteRevision` confirms the change (or settles to the iPad's winning Muted state if Unmute was refused). If 3 seconds pass without confirmation, control expires (`Timing.receiverSenderDeadlineMs`), or non-silent audio arrives for longer than `250 ms` (`Timing.receiverMutedAudioGraceMs`) while the last confirmed state says Muted, the Mac shows `"Mute unknown"` alongside live audio waves without closing the link.

### Control provenance and revocation

- Every `ctl` message arrives inside DTLS-SCTP authenticated by the peer's SDP certificate fingerprint. The link adapter publishes `.channelOpen` once before the first `.control(...)` and keeps FIFO order of accepted controls ahead of remote `.closed(...)`. Any `.control(...)` before `.channelOpen` is dropped.
- A valid `bye("revoked")` received after `.channelOpen` on a committed link of the current epoch and active revision with `seq > seen` halts `SenderMachine` immediately (closing gates and links, stopping capture, cancelling retries, keeping the stored credential). If `bye("revoked")` is lost, unsigned `RejectPlain(1)` retries every `5000 ms` and halts after at least `3` attempts spanning at least `15000 ms`.

## 8. Timers and limits (`Timing.swift`)

| Constant | Value | Meaning |
| --- | --- | --- |
| `defaultPort` | `47611` | Default Mac TCP signalling/pairing port |
| `frameWaitTimeoutMs` | `5000 ms` | Per-frame TCP read timeout |
| `pairingCodeLifetimeMs` | `600000 ms` | Pairing code validity (10 min) |
| `pendingCredentialLifetimeMs` | `600000 ms` | Pending replacement expiry on Mac (10 min) |
| `senderOpenTimeoutMs` | `3000 ms` | Total TCP open + Hello/Challenge deadline |
| `senderConnectStaggerMs` | `400 ms` | Interval between staggered TCP connects (none in last 400 ms) |
| `senderMaxParallelConnects` | `3` | Maximum concurrent in-flight TCP connects |
| `senderNegotiationTimeoutMs` | `2500 ms` | Offer/Answer negotiation deadline |
| `senderVerifyTimeoutMs` | `3000 ms` | Candidate link verification + proof deadline |
| `senderRetryDelayMs` | `500 ms` | Ordinary reconnect retry delay |
| `senderAdvisoryRetryDelayMs` | `5000 ms` | Retry delay after unsigned `notRecognised` |
| `senderRefusalHaltCount` / `SpanMs` | `3` / `15000 ms` | Halt threshold on repeated unsigned `notRecognised` |
| `senderSnapshotIntervalMs` | `1000 ms` | Periodic `ctl` `state` cadence |
| `senderSendingIndicatorMaxAudioAgeMs` | `1500 ms` | Max audio-advance age for `Sending` UI indicator |
| `senderReportDeadlineMs` | `3000 ms` | Sender watchdog for fresh `health` report |
| `senderAudioDeadlineMs` | `3000 ms` | Sender watchdog for advancing `rx` while running |
| `senderEchoedSnapshotMaxAgeMs` | `3000 ms` | Max age of echoed `state` seq for fresh health |
| `receiverRecheckIntervalMs` | `30000 ms` | Periodic Mac Tailscale identity/listener check |
| `receiverAnswerTimeoutMs` | `2000 ms` | Mac Offer application + Answer gathering deadline |
| `receiverVerifyTimeoutMs` | `5000 ms` | Mac staged-link verification + selection deadline |
| `receiverHealthIntervalMs` | `500 ms` | Periodic `ctl` `health` cadence |
| `receiverSenderDeadlineMs` | `3000 ms` | Mac deadline for sender `state` (marks control delayed and mute unknown on running link) |
| `receiverAudioDeadlineMs` | `1500 ms` | Mac deadline for advancing audio RTP (silences route and arms drop) |
| `receiverDropTimeoutMs` | `60000 ms` | Stalled active link drop deadline |
| `receiverOutputRetryDelayMs` | `2000 ms` | Retry interval for unavailable output device while links exist |
| `receiverOutputStopDelayMs` | `5000 ms` | Idle grace period before stopping AUHAL |
| `receiverRaceHealthAckMaxAgeMs` | `1500 ms` | Max age of health ack for incumbent `A` to beat candidate `B` |
| `receiverSnapshotMaxAgeMs` | `3000 ms` | Max age of sender snapshot to count as current |
| `receiverMuteConfirmTimeoutMs` | `3000 ms` | Max wait for iPad `state` snapshot confirming a remote mute request |
| `receiverMutedAudioGraceMs` | `250 ms` | Grace window before arriving audio while muted enters `"Mute unknown"` |
