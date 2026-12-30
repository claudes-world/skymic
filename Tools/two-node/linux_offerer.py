#!/usr/bin/env python3
"""
Two-node WebRTC test peer (Linux Offerer using aiortc) for two-node Tailscale boundary testing.

Test-only peer (never part of the product). Uses only Python stdlib + aiortc (+ bundled PyAV).
- Restricts aioice host candidate gathering strictly to the Linux Tailscale IPv4 address.
- Generates a real 48 kHz mono 440 Hz sine-wave tone (MediaStreamTrack) and opens a reliable
  ordered in-band `ctl` data channel.
- Translates aiortc's Offer SDP strictly in this test script so it conforms to MicLinkRTC's
  strict SDPProcessor.validateRemoteSDP without ever loosening product validation.
- Connects over Tailscale TCP to the macOS RTCLink receiver (`TwoNodeRunnerTests`) for N runs,
  verifies boundary, ctl exchange, and decoded 440 Hz tone on macOS, and reports metrics.
"""

import argparse
import array
import asyncio
import fractions
import hashlib
import hmac
import json
import math
import os
import random
import socket
import struct
import sys
import time
import zlib
from typing import Any

import aioice.ice
import av
from aiortc import MediaStreamTrack, RTCConfiguration, RTCPeerConnection, RTCSessionDescription


def install_tailscale_only_host_filter(tailscale_ip: str) -> None:
    """Force aioice to gather and bind sockets ONLY on the specified Tailscale IPv4 address."""
    def _only_tailscale(use_ipv4: bool, use_ipv6: bool) -> list[str]:
        return [tailscale_ip] if use_ipv4 else []

    aioice.ice.get_host_addresses = _only_tailscale


class PythonUDPImpairment:
    """Emulates packet loss and round-trip latency strictly inside Python aioice sockets."""

    def __init__(self, loss_pct: float, rtt_ms: float, seed: int = 20261229) -> None:
        self.loss_prob = max(0.0, min(1.0, loss_pct / 100.0))
        self.one_way_s = max(0.0, rtt_ms / 2000.0)
        self.rng = random.Random(seed)
        self.tx_total = 0
        self.tx_dropped = 0
        self.rx_total = 0
        self.rx_dropped = 0

    def install(self) -> None:
        if self.loss_prob <= 0.0 and self.one_way_s <= 0.0:
            return
        impair = self
        orig_connection_made = aioice.ice.StunProtocol.connection_made
        orig_datagram_received = aioice.ice.StunProtocol.datagram_received
        orig_connection_lost = aioice.ice.StunProtocol.connection_lost

        class _ImpairedTransportProxy:
            def __init__(self, real_transport: Any, handles: set[asyncio.TimerHandle]) -> None:
                self._real = real_transport
                self._handles = handles
                self._closed = False

            def sendto(self, data: bytes, addr: Any = None) -> None:
                if self._closed:
                    return
                impair.tx_total += 1
                if impair.loss_prob > 0.0 and impair.rng.random() < impair.loss_prob:
                    impair.tx_dropped += 1
                    return
                if impair.one_way_s <= 0.0:
                    self._real.sendto(data, addr)
                    return
                loop = asyncio.get_running_loop()

                def _deliver() -> None:
                    self._handles.discard(h)
                    if not self._closed:
                        try:
                            self._real.sendto(data, addr)
                        except Exception:
                            pass

                h = loop.call_later(impair.one_way_s, _deliver)
                self._handles.add(h)

            def close(self) -> None:
                self._closed = True
                for h in list(self._handles):
                    h.cancel()
                self._handles.clear()
                self._real.close()

            def __getattr__(self, name: str) -> Any:
                return getattr(self._real, name)

        def patched_connection_made(proto_self: Any, transport: Any) -> None:
            handles: set[asyncio.TimerHandle] = set()
            proto_self._impair_handles = handles
            proto_self._impair_closed = False
            proxy = _ImpairedTransportProxy(transport, handles)
            orig_connection_made(proto_self, proxy)

        def patched_connection_lost(proto_self: Any, exc: Any) -> None:
            proto_self._impair_closed = True
            for h in list(getattr(proto_self, "_impair_handles", ())):
                h.cancel()
            getattr(proto_self, "_impair_handles", set()).clear()
            orig_connection_lost(proto_self, exc)

        def patched_datagram_received(proto_self: Any, data: bytes, addr: Any) -> None:
            if getattr(proto_self, "_impair_closed", False):
                return
            impair.rx_total += 1
            if impair.loss_prob > 0.0 and impair.rng.random() < impair.loss_prob:
                impair.rx_dropped += 1
                return
            if impair.one_way_s <= 0.0:
                orig_datagram_received(proto_self, data, addr)
                return
            loop = asyncio.get_running_loop()
            handles = getattr(proto_self, "_impair_handles", None)
            if handles is None:
                handles = set()
                proto_self._impair_handles = handles

            def _deliver() -> None:
                handles.discard(h)
                if not getattr(proto_self, "_impair_closed", False):
                    orig_datagram_received(proto_self, data, addr)

            h = loop.call_later(impair.one_way_s, _deliver)
            handles.add(h)

        aioice.ice.StunProtocol.connection_made = patched_connection_made  # type: ignore[assignment]
        aioice.ice.StunProtocol.datagram_received = patched_datagram_received  # type: ignore[assignment]
        aioice.ice.StunProtocol.connection_lost = patched_connection_lost  # type: ignore[assignment]

    def summary(self) -> dict[str, Any]:
        tx_pct = round(100.0 * self.tx_dropped / self.tx_total, 2) if self.tx_total else 0.0
        rx_pct = round(100.0 * self.rx_dropped / self.rx_total, 2) if self.rx_total else 0.0
        return {
            "configured_loss_pct": round(self.loss_prob * 100.0, 2),
            "configured_rtt_ms": round(self.one_way_s * 2000.0, 1),
            "tx_total": self.tx_total,
            "tx_dropped": self.tx_dropped,
            "tx_loss_pct": tx_pct,
            "rx_total": self.rx_total,
            "rx_dropped": self.rx_dropped,
            "rx_loss_pct": rx_pct,
        }


def build_wrong_cred_stun_binding_request() -> bytes:
    """Builds a syntactically valid RFC 5389 STUN Binding Request with wrong ICE credentials."""
    tx_id = os.urandom(12)
    magic = 0x2112A442
    attrs = bytearray()

    def add_attr(atype: int, val: bytes) -> None:
        attrs.extend(struct.pack("!HH", atype, len(val)))
        attrs.extend(val)
        pad = (-len(val)) % 4
        if pad:
            attrs.extend(b"\x00" * pad)

    add_attr(0x0006, b"wrongUfrag:attackerUfrag")  # USERNAME
    add_attr(0x0024, struct.pack("!I", 1853824767))  # PRIORITY
    add_attr(0x0025, b"")  # USE-CANDIDATE
    add_attr(0x802A, struct.pack("!Q", 0x1122334455667788))  # ICE-CONTROLLING

    # MESSAGE-INTEGRITY (20 bytes HMAC-SHA1 with bogus key)
    len_with_mi = len(attrs) + 24
    hdr_for_mi = struct.pack("!HHI12s", 0x0001, len_with_mi, magic, tx_id)
    mi = hmac.new(b"wrong-ice-password-01234567", hdr_for_mi + bytes(attrs), hashlib.sha1).digest()
    add_attr(0x0008, mi)

    # FINGERPRINT (CRC32 XOR 0x5354554E)
    len_with_fp = len(attrs) + 8
    hdr_for_fp = struct.pack("!HHI12s", 0x0001, len_with_fp, magic, tx_id)
    crc = (zlib.crc32(hdr_for_fp + bytes(attrs)) ^ 0x5354554E) & 0xFFFFFFFF
    add_attr(0x8028, struct.pack("!I", crc))

    return struct.pack("!HHI12s", 0x0001, len(attrs), magic, tx_id) + bytes(attrs)


class SineToneAudioTrack(MediaStreamTrack):
    """Generates a continuous 48 kHz mono 440 Hz sine wave in 20 ms (960-sample) s16 frames."""

    kind = "audio"

    def __init__(self, sample_rate: int = 48000, freq_hz: float = 440.0, amplitude: int = 12000) -> None:
        super().__init__()
        self.sample_rate = sample_rate
        self.samples_per_frame = 960  # 20 ms @ 48 kHz
        self.freq_hz = freq_hz
        self.amplitude = amplitude
        self._pts = 0
        self._phase = 0.0
        self._phase_step = 2.0 * math.pi * freq_hz / float(sample_rate)
        self._start_time = None

    async def recv(self) -> av.AudioFrame:
        now = time.monotonic()
        if self._start_time is None:
            self._start_time = now
        else:
            target = self._start_time + (self._pts / float(self.sample_rate))
            delay = target - now
            if delay > 0:
                await asyncio.sleep(delay)

        pcm = array.array("h", [0] * self.samples_per_frame)
        phase = self._phase
        step = self._phase_step
        amp = self.amplitude
        two_pi = 2.0 * math.pi
        for i in range(self.samples_per_frame):
            pcm[i] = int(amp * math.sin(phase))
            phase += step
            if phase >= two_pi:
                phase -= two_pi
        self._phase = phase

        frame = av.AudioFrame(format="s16", layout="mono", samples=self.samples_per_frame)
        frame.sample_rate = self.sample_rate
        frame.pts = self._pts
        frame.time_base = fractions.Fraction(1, self.sample_rate)
        frame.planes[0].update(pcm.tobytes())
        self._pts += self.samples_per_frame
        return frame


def translate_aiortc_offer_sdp(raw_sdp: str, tailscale_ip: str) -> str:
    """
    Translate aiortc's Offer SDP strictly inside this test script to match MicLinkRTC boundary rules:
    - Strip non-SHA-256 fingerprints (`sha-384`, `sha-512`) while keeping `sha-256`.
    - Strip `a=rtcp:` lines (`a=rtcp:9 IN IP4 0.0.0.0` is redundant with `a=rtcp-mux`).
    - Retain ONLY conforming IPv4 UDP host candidates on `tailscale_ip`, align `c=IN IP4`,
      ensure `a=sendonly` on `m=audio`, and render canonical CRLF.
    """
    raw_lines = [line for line in raw_sdp.replace("\r\n", "\n").split("\n") if line]

    session_lines: list[str] = []
    sections: list[list[str]] = []
    for line in raw_lines:
        if line.startswith("m="):
            sections.append([line])
        elif not sections:
            session_lines.append(line)
        else:
            sections[-1].append(line)

    out_session: list[str] = []
    for line in session_lines:
        if line.startswith("a=fingerprint:") and not line.lower().startswith("a=fingerprint:sha-256 "):
            continue
        if line.startswith("c="):
            out_session.append(f"c=IN IP4 {tailscale_ip}")
        elif line.startswith("a=altc:") or line.startswith("a=remote-candidates:") or line.startswith("a=candidate:"):
            continue
        else:
            out_session.append(line)

    out_sections: list[list[str]] = []
    for sec in sections:
        m_parts = sec[0].split(" ")
        is_audio = (m_parts[0] == "m=audio")
        out: list[str] = [sec[0]]

        has_c = False
        has_dir = False
        sec_candidates: list[tuple[int, str]] = []
        for line in sec[1:]:
            if line.startswith("c="):
                out.append(f"c=IN IP4 {tailscale_ip}")
                has_c = True
            elif line.startswith("a=rtcp:"):
                continue
            elif line.startswith("a=fingerprint:") and not line.lower().startswith("a=fingerprint:sha-256 "):
                continue
            elif line.startswith("a=candidate:"):
                parts = line[len("a=candidate:"):].split(" ")
                if len(parts) >= 8 and parts[1] == "1" and parts[2].lower() == "udp" and parts[4] == tailscale_ip and parts[7].lower() == "host":
                    sec_candidates.append((int(parts[5]), line))
            elif line == "a=end-of-candidates":
                continue
            elif line.startswith("a=altc:") or line.startswith("a=remote-candidates:"):
                continue
            elif is_audio and line in ("a=sendonly", "a=recvonly", "a=sendrecv", "a=inactive"):
                out.append("a=sendonly")
                has_dir = True
            else:
                out.append(line)

        if not sec_candidates:
            raise ValueError(f"Section {m_parts[0]} has no UDP host candidate on {tailscale_ip}")
        # Align m= port to this section's validated Tailscale host candidate port.
        m_parts[1] = str(sec_candidates[0][0])
        out[0] = " ".join(m_parts)

        if not has_c:
            out.insert(1, f"c=IN IP4 {tailscale_ip}")
        if is_audio and not has_dir:
            out.append("a=sendonly")

        for _, cline in sec_candidates:
            out.append(cline)
        out.append("a=end-of-candidates")
        out_sections.append(out)

    all_lines = list(out_session)
    for sec in out_sections:
        all_lines.extend(sec)
    return "\r\n".join(all_lines) + "\r\n"


async def rpc_call(host: str, port: int, req: dict[str, Any], timeout: float = 10.0) -> dict[str, Any]:
    reader, writer = await asyncio.wait_for(asyncio.open_connection(host, port), timeout=timeout)
    try:
        wire = (json.dumps(req, separators=(",", ":")) + "\n").encode("utf-8")
        writer.write(wire)
        await writer.drain()
        line = await asyncio.wait_for(reader.readline(), timeout=timeout)
        if not line:
            raise RuntimeError("EOF from the macOS signaling peer")
        return json.loads(line.decode("utf-8"))
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass


async def run_all(args: argparse.Namespace) -> int:
    install_tailscale_only_host_filter(args.linux_ip)
    impairment = PythonUDPImpairment(args.loss_pct, args.rtt_ms, seed=args.seed)
    impairment.install()
    is_impaired = (args.loss_pct > 0.0 or args.rtt_ms > 0.0)

    verified = 0
    tone_verified = 0
    ctl_verified = 0
    foreign_pairs = 0
    failures = 0
    connect_ms_list: list[float] = []
    measured_rtt_ms_list: list[float] = []
    step_records: list[dict[str, Any]] = []
    foreign_details: list[str] = []
    failure_details: list[str] = []
    all_local_ports: set[int] = set()
    pair_observations: list[dict[str, Any]] = []

    run_t0 = time.monotonic()

    for idx in range(1, args.count + 1):
        conn_id = f"{args.id_prefix}-{idx}"
        t0 = time.monotonic()
        pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        track = SineToneAudioTrack()
        pc.addTransceiver(track, direction="sendonly")
        dc = pc.createDataChannel("ctl", ordered=True)

        ctl_open_ev = asyncio.Event()
        ctl_health_ev = asyncio.Event()
        ctl_received: list[dict[str, Any]] = []

        @dc.on("open")
        def _on_open():
            ctl_open_ev.set()
            msg = json.dumps({
                "v": 1,
                "t": "state",
                "seq": 1,
                "ack": 0,
                "capture": "running",
                "muted": False,
            }, separators=(",", ":"))
            try:
                dc.send(msg)
            except Exception:
                pass

        @dc.on("message")
        def _on_msg(message):
            if isinstance(message, str):
                try:
                    parsed = json.loads(message)
                    ctl_received.append(parsed)
                    if parsed.get("t") == "health":
                        ctl_health_ev.set()
                except Exception:
                    pass

        mac_opened = False
        try:
            offer = await pc.createOffer()
            await pc.setLocalDescription(offer)
            t_offer_gathered = time.monotonic()
            translated_offer = translate_aiortc_offer_sdp(pc.localDescription.sdp, args.linux_ip)

            offer_audio_port: int | None = None
            in_audio_sec = False
            for line in translated_offer.split("\r\n"):
                if line.startswith("m=audio "):
                    in_audio_sec = True
                elif line.startswith("m="):
                    in_audio_sec = False
                if line.startswith("a=candidate:"):
                    parts = line[len("a=candidate:"):].split(" ")
                    if len(parts) >= 6:
                        try:
                            p = int(parts[5])
                            all_local_ports.add(p)
                            if in_audio_sec and offer_audio_port is None:
                                offer_audio_port = p
                        except ValueError:
                            pass

            t_offer_rpc_start = time.monotonic()
            resp = await rpc_call(args.mac_ip, args.mac_port, {
                "cmd": "offer",
                "id": conn_id,
                "sdp": translated_offer,
            })
            t_offer_rpc_end = time.monotonic()
            mac_opened = True
            if not resp.get("ok"):
                if resp.get("violationCount", 0) > 0 or resp.get("error") == "boundaryViolation":
                    foreign_pairs += 1
                    foreign_details.append(
                        f"{conn_id}: during-answer violationCount={resp.get('violationCount')} pairs={resp.get('mismatchPairs')}"
                    )
                else:
                    failures += 1
                    failure_details.append(f"{conn_id}: mac offer rejected: {resp.get('error')}")
                await pc.close()
                continue

            await pc.setRemoteDescription(RTCSessionDescription(sdp=resp["sdp"], type="answer"))
            t_linux_answer_applied = time.monotonic()

            # Poll macOS status until verified+ctlOpen or closed!
            deadline = time.monotonic() + (16.0 if is_impaired else 8.0)
            status: dict[str, Any] = {}
            status_poll_count = 0
            status_poll_rpc_ms = 0.0
            status_poll_sleep_ms = 0.0
            while time.monotonic() < deadline:
                t_p0 = time.monotonic()
                status = await rpc_call(args.mac_ip, args.mac_port, {"cmd": "status", "id": conn_id})
                status_poll_rpc_ms += (time.monotonic() - t_p0) * 1000.0
                status_poll_count += 1
                if status.get("closed"):
                    break
                if status.get("verified") and status.get("ctlOpen"):
                    break
                t_s0 = time.monotonic()
                await asyncio.sleep(0.025)
                status_poll_sleep_ms += (time.monotonic() - t_s0) * 1000.0

            if status.get("closed"):
                if status.get("violationCount", 0) > 0 or "boundaryViolation" in status.get("closedReasons", []):
                    foreign_pairs += 1
                    foreign_details.append(
                        f"{conn_id}: violationCount={status.get('violationCount')} pairs={status.get('mismatchPairs')}"
                    )
                else:
                    failures += 1
                    failure_details.append(f"{conn_id}: mac closed={status.get('closedReasons')}")
            elif status.get("verified") and status.get("ctlOpen"):
                connect_ms = (time.monotonic() - t0) * 1000.0
                connect_ms_list.append(connect_ms)
                verified += 1
                mac_t = status.get("timings") or {}
                step_records.append({
                    "conn_id": conn_id,
                    "connect_ms": round(connect_ms, 2),
                    "linux_offer_gather_ms": round((t_offer_gathered - t0) * 1000.0, 2),
                    "linux_offer_rpc_ms": round((t_offer_rpc_end - t_offer_rpc_start) * 1000.0, 2),
                    "linux_answer_applied_ms": round((t_linux_answer_applied - t0) * 1000.0, 2),
                    "linux_set_remote_ms": round((t_linux_answer_applied - t_offer_rpc_end) * 1000.0, 2),
                    "status_poll_count": status_poll_count,
                    "status_poll_rpc_ms": round(status_poll_rpc_ms, 2),
                    "status_poll_sleep_ms": round(status_poll_sleep_ms, 2),
                    "mac_gather_ms": round(float(resp.get("gatherMs", -1.0)), 2),
                    "mac_answer_applied_ms": mac_t.get("answerAppliedMs", -1.0),
                    "mac_pair_selected_ms": mac_t.get("pairSelectedMs", -1.0),
                    "mac_dtls_connected_ms": mac_t.get("dtlsConnectedMs", -1.0),
                    "mac_first_stats_dispatched_ms": mac_t.get("firstStatsDispatchedMs", -1.0),
                    "mac_first_stats_completed_ms": mac_t.get("firstStatsCompletedMs", -1.0),
                    "mac_verifying_stats_dispatched_ms": mac_t.get("verifyingStatsDispatchedMs", -1.0),
                    "mac_verifying_stats_completed_ms": mac_t.get("verifyingStatsCompletedMs", -1.0),
                    "mac_boundary_verified_ms": mac_t.get("boundaryVerifiedMs", -1.0),
                    "mac_ctl_open_ms": mac_t.get("ctlOpenMs", -1.0),
                    "mac_first_stats_duration_ms": mac_t.get("firstStatsDurationMs", -1.0),
                    "mac_max_stats_duration_ms": mac_t.get("maxStatsDurationMs", -1.0),
                    "mac_stats_dispatch_count": mac_t.get("statsDispatchCount", -1),
                    "mac_stats_complete_count": mac_t.get("statsCompleteCount", -1),
                    "mac_stale_cache_reject_count": mac_t.get("staleCacheRejectCount", -1),
                    "mac_stale_epoch_discard_count": mac_t.get("staleEpochDiscardCount", -1),
                })

                # Wait for real decoded 440 Hz tone on macOS AND ctl health back to Linux!
                tone_deadline = time.monotonic() + (10.0 if is_impaired else 4.0)
                got_tone = False
                while time.monotonic() < tone_deadline:
                    status = await rpc_call(args.mac_ip, args.mac_port, {"cmd": "status", "id": conn_id})
                    if status.get("closed"):
                        break
                    if (
                        status.get("rxPackets", 0) >= 5
                        and status.get("nonSilentCallbacks", 0) >= 3
                        and status.get("peakAbsSample", 0) > 500
                        and ctl_health_ev.is_set()
                    ):
                        got_tone = True
                        break
                    await asyncio.sleep(0.04)

                if status.get("closed") and (
                    status.get("violationCount", 0) > 0 or "boundaryViolation" in status.get("closedReasons", [])
                ):
                    verified -= 1
                    foreign_pairs += 1
                    foreign_details.append(
                        f"{conn_id}: mid-call violation pairs={status.get('mismatchPairs')}"
                    )
                else:
                    sp = status.get("selectedPair") or {}
                    if sp:
                        rtt_val = sp.get("rttMs", -1.0)
                        if isinstance(rtt_val, (int, float)) and rtt_val >= 0:
                            measured_rtt_ms_list.append(float(rtt_val))
                        pair_observations.append({
                            "conn_id": conn_id,
                            "offer_audio_port": offer_audio_port,
                            "localType": sp.get("localType"),
                            "localAddress": sp.get("localAddress"),
                            "localPort": sp.get("localPort"),
                            "remoteType": sp.get("remoteType"),
                            "remoteAddress": sp.get("remoteAddress"),
                            "remotePort": sp.get("remotePort"),
                            "rttMs": rtt_val,
                            "portMatchesOffer": sp.get("remotePort") == offer_audio_port,
                        })
                    if got_tone:
                        tone_verified += 1
                    if ctl_health_ev.is_set():
                        ctl_verified += 1
                    if not got_tone:
                        failures += 1
                        failure_details.append(
                            f"{conn_id}: verified but tone/ctl incomplete (rx={status.get('rxPackets')}, nonSilent={status.get('nonSilentCallbacks')}, peak={status.get('peakAbsSample')}, ctlHealth={ctl_health_ev.is_set()})"
                        )
            else:
                failures += 1
                failure_details.append(
                    f"{conn_id}: timeout (verified={status.get('verified')}, ctlOpen={status.get('ctlOpen')}, ice={pc.iceConnectionState}, conn={pc.connectionState})"
                )
        except Exception as exc:
            failures += 1
            failure_details.append(f"{conn_id}: exception={exc!r}")
        finally:
            try:
                await pc.close()
            except Exception:
                pass
            if mac_opened:
                try:
                    await rpc_call(args.mac_ip, args.mac_port, {"cmd": "close", "id": conn_id})
                except Exception:
                    pass

        if idx % 20 == 0 or idx == args.count:
            print(
                f"PROGRESS {idx}/{args.count} verified={verified} tone={tone_verified} foreign={foreign_pairs} failures={failures}",
                flush=True,
            )

    # Optional cross-tailnet-address wrong-credential STUN check (from linux_ip to a Mac receiver paired with mac_ip).
    cross_stun_result: dict[str, Any] | None = None
    if args.check_cross_tailnet_stun:
        start_resp = await rpc_call(args.mac_ip, args.mac_port, {"cmd": "local_pair_start"})
        if not start_resp.get("ok"):
            failures += 1
            failure_details.append(f"cross-tailnet-stun: local_pair_start failed: {start_resp}")
        else:
            rx_port = int(start_resp["receiverPort"])
            expected_offer_port = int(start_resp["expectedOfferPort"])
            pkts_before = int(start_resp["rxPackets"])
            udp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                udp_sock.bind((args.linux_ip, 0))
                for _ in range(25):
                    udp_sock.sendto(build_wrong_cred_stun_binding_request(), (args.mac_ip, rx_port))
            finally:
                udp_sock.close()
            await asyncio.sleep(0.5)
            after_resp = await rpc_call(args.mac_ip, args.mac_port, {"cmd": "local_pair_status"})
            await rpc_call(args.mac_ip, args.mac_port, {"cmd": "local_pair_close"})
            ok_stun = (
                after_resp.get("ok") is True
                and after_resp.get("verified") is True
                and after_resp.get("closed") is False
                and after_resp.get("violationCount") == 0
                and int(after_resp.get("rxPackets", 0)) > pkts_before
                and int(after_resp.get("selectedRemotePort", 0)) == expected_offer_port
                and int(after_resp.get("selectedLocalPort", 0)) == rx_port
            )
            cross_stun_result = {
                "attacker_ip": args.linux_ip,
                "target": f"{args.mac_ip}:{rx_port}",
                "packets_sent": 25,
                "pkts_before": pkts_before,
                "after": after_resp,
                "unchanged": ok_stun,
            }
            if not ok_stun:
                failures += 1
                failure_details.append(f"cross-tailnet-stun failed: {cross_stun_result}")
            print(f"CROSS_TAILNET_STUN_CHECK unchanged={ok_stun} {cross_stun_result}", flush=True)

    # Ask macOS listener to shut down cleanly (unless --no-shutdown is set for interleaved runs).
    if not args.no_shutdown:
        try:
            await rpc_call(args.mac_ip, args.mac_port, {"cmd": "shutdown"})
        except Exception:
            pass

    def summarize(vals: list[float]) -> dict[str, Any]:
        clean = sorted(v for v in vals if isinstance(v, (int, float)) and v >= 0)
        if not clean:
            return {"n": 0, "min": -1, "median": -1, "mean": -1, "p95": -1, "max": -1}
        return {
            "n": len(clean),
            "min": round(clean[0], 2),
            "median": round(clean[len(clean) // 2], 2),
            "mean": round(sum(clean) / len(clean), 2),
            "p95": round(clean[min(len(clean) - 1, int(len(clean) * 0.95))], 2),
            "max": round(clean[-1], 2),
        }

    def delta_list(k_end: str, k_start: str) -> list[float]:
        out: list[float] = []
        for r in step_records:
            a, b = r.get(k_start, -1), r.get(k_end, -1)
            if isinstance(a, (int, float)) and isinstance(b, (int, float)) and a >= 0 and b >= 0:
                out.append(float(b) - float(a))
        return out

    step_summary = {
        "connect_ms": summarize([r["connect_ms"] for r in step_records]),
        "linux_offer_gather_ms": summarize([r["linux_offer_gather_ms"] for r in step_records]),
        "linux_offer_rpc_ms": summarize([r["linux_offer_rpc_ms"] for r in step_records]),
        "linux_answer_applied_ms": summarize([r["linux_answer_applied_ms"] for r in step_records]),
        "status_poll_count": summarize([float(r["status_poll_count"]) for r in step_records]),
        "status_poll_rpc_ms": summarize([r["status_poll_rpc_ms"] for r in step_records]),
        "status_poll_sleep_ms": summarize([r["status_poll_sleep_ms"] for r in step_records]),
        "mac_answer_applied_ms": summarize([r["mac_answer_applied_ms"] for r in step_records]),
        "mac_pair_selected_ms": summarize([r["mac_pair_selected_ms"] for r in step_records]),
        "mac_dtls_connected_ms": summarize([r["mac_dtls_connected_ms"] for r in step_records]),
        "mac_first_stats_dispatched_ms": summarize([r["mac_first_stats_dispatched_ms"] for r in step_records]),
        "mac_first_stats_completed_ms": summarize([r["mac_first_stats_completed_ms"] for r in step_records]),
        "mac_verifying_stats_dispatched_ms": summarize([r["mac_verifying_stats_dispatched_ms"] for r in step_records]),
        "mac_verifying_stats_completed_ms": summarize([r["mac_verifying_stats_completed_ms"] for r in step_records]),
        "mac_boundary_verified_ms": summarize([r["mac_boundary_verified_ms"] for r in step_records]),
        "mac_ctl_open_ms": summarize([r["mac_ctl_open_ms"] for r in step_records]),
        "mac_first_stats_duration_ms": summarize([r["mac_first_stats_duration_ms"] for r in step_records]),
        "mac_max_stats_duration_ms": summarize([r["mac_max_stats_duration_ms"] for r in step_records]),
        "mac_stats_dispatch_count": summarize([float(r["mac_stats_dispatch_count"]) for r in step_records]),
        "mac_stale_cache_reject_count": summarize([float(r["mac_stale_cache_reject_count"]) for r in step_records]),
        "delta_answer_to_pair_ms": summarize(delta_list("mac_pair_selected_ms", "mac_answer_applied_ms")),
        "delta_pair_to_dtls_ms": summarize(delta_list("mac_dtls_connected_ms", "mac_pair_selected_ms")),
        "delta_dtls_to_first_stats_disp_ms": summarize(delta_list("mac_first_stats_dispatched_ms", "mac_dtls_connected_ms")),
        "delta_dtls_to_verify_stats_disp_ms": summarize(delta_list("mac_verifying_stats_dispatched_ms", "mac_dtls_connected_ms")),
        "delta_verify_stats_dur_ms": summarize(delta_list("mac_verifying_stats_completed_ms", "mac_verifying_stats_dispatched_ms")),
        "delta_answer_to_verified_ms": summarize(delta_list("mac_boundary_verified_ms", "mac_answer_applied_ms")),
        "delta_answer_to_ctl_open_ms": summarize(delta_list("mac_ctl_open_ms", "mac_answer_applied_ms")),
    }

    elapsed_s = time.monotonic() - run_t0
    s_ms = sorted(connect_ms_list)
    r_ms = sorted(measured_rtt_ms_list)
    stats = {
        "pid": os.getpid(),
        "total": args.count,
        "verified": verified,
        "tone_verified": tone_verified,
        "ctl_verified": ctl_verified,
        "foreign_pairs": foreign_pairs,
        "failures": failures,
        "connect_ms": {
            "min": round(s_ms[0], 1) if s_ms else -1,
            "median": round(s_ms[len(s_ms) // 2], 1) if s_ms else -1,
            "mean": round(sum(s_ms) / len(s_ms), 1) if s_ms else -1,
            "p95": round(s_ms[min(len(s_ms) - 1, int(len(s_ms) * 0.95))], 1) if s_ms else -1,
            "max": round(s_ms[-1], 1) if s_ms else -1,
        },
        "measured_rtt_ms": {
            "min": round(r_ms[0], 1) if r_ms else -1,
            "median": round(r_ms[len(r_ms) // 2], 1) if r_ms else -1,
            "mean": round(sum(r_ms) / len(r_ms), 1) if r_ms else -1,
            "p95": round(r_ms[min(len(r_ms) - 1, int(len(r_ms) * 0.95))], 1) if r_ms else -1,
            "max": round(r_ms[-1], 1) if r_ms else -1,
        },
        "step_summary": step_summary,
        "step_records": step_records,
        "impairment": impairment.summary(),
        "elapsed_s": round(elapsed_s, 2),
        "all_local_ports_count": len(all_local_ports),
        "pair_observations_count": len(pair_observations),
        "pair_port_match_count": sum(1 for p in pair_observations if p.get("portMatchesOffer")),
        "pair_remote_types": sorted({str(p.get("remoteType")) for p in pair_observations}),
        "pair_local_types": sorted({str(p.get("localType")) for p in pair_observations}),
        "pair_observations_sample": pair_observations[:5],
        "cross_tailnet_stun": cross_stun_result,
        "foreign_details": foreign_details,
        "failure_details": failure_details,
    }
    if args.out:
        with open(args.out, "w") as f:
            json.dump(stats, f, indent=2)

    print(
        f"TWO_NODE_SUMMARY total={args.count} verified={verified} toneVerified={tone_verified} "
        f"ctlVerified={ctl_verified} foreignPairs={foreign_pairs} failures={failures} "
        f"connectMs=(min:{stats['connect_ms']['min']},median:{stats['connect_ms']['median']},"
        f"mean:{stats['connect_ms']['mean']},p95:{stats['connect_ms']['p95']},max:{stats['connect_ms']['max']}) "
        f"rttMs=(median:{stats['measured_rtt_ms']['median']},mean:{stats['measured_rtt_ms']['mean']}) "
        f"impair={stats['impairment']} elapsed={stats['elapsed_s']}s",
        flush=True,
    )
    if foreign_details:
        print("TWO_NODE_FOREIGN_DETAILS:", " | ".join(foreign_details[:20]), flush=True)
    if failure_details:
        print("TWO_NODE_FAILURE_DETAILS:", " | ".join(failure_details[:20]), flush=True)

    return 0 if (failures == 0 and tone_verified == verified) else 1


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--linux-ip", required=True, help="Linux Tailscale IPv4 address")
    parser.add_argument("--mac-ip", required=True, help="Mac Tailscale IPv4 address")
    parser.add_argument("--mac-port", type=int, default=47699)
    parser.add_argument("--count", type=int, default=100)
    parser.add_argument("--loss-pct", type=float, default=0.0)
    parser.add_argument("--rtt-ms", type=float, default=0.0)
    parser.add_argument("--seed", type=int, default=20261229)
    parser.add_argument("--check-cross-tailnet-stun", action="store_true")
    parser.add_argument("--no-shutdown", action="store_true")
    parser.add_argument("--id-prefix", default="conn")
    parser.add_argument("--out", default="")
    args = parser.parse_args()
    sys.exit(asyncio.run(run_all(args)))


if __name__ == "__main__":
    main()
