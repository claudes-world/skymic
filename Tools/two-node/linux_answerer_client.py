#!/usr/bin/env python3
"""
Two-node WebRTC test peer (Linux Answerer connecting over Tailscale TCP to macOS Offerer).

Test-only peer (never part of the product). Uses only Python stdlib + aiortc (+ bundled PyAV).
- Initiates TCP signaling to macOS (works under one-way Tailscale ACLs from Linux to macOS).
- macOS is the WebRTC Offerer (`RTCLink.makeSender` sending 440 Hz synthetic tone + `ctl`).
- Linux aiortc is the WebRTC Answerer restricted strictly to its Tailscale IPv4 address.
- Translates aiortc's Answer SDP strictly in this test script to conform to MicLinkRTC's
  untouched `SDPProcessor.validateRemoteSDP`.
- Runs N connections, verifies decoded 440 Hz tone on Linux, exchanges `ctl`, and reports metrics.
"""

import argparse
import array
import asyncio
import json
import os
import sys
import time
from typing import Any, Optional

import aioice.ice
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription


def install_tailscale_only_host_filter(tailscale_ip: str) -> None:
    def _only_tailscale(use_ipv4: bool, use_ipv6: bool) -> list[str]:
        return [tailscale_ip] if use_ipv4 else []

    aioice.ice.get_host_addresses = _only_tailscale


def compute_frame_peak_pcm(frame) -> int:
    fmt = frame.format.name
    if fmt in ("s16", "s16p"):
        peak = 0
        for plane in frame.planes:
            samples = array.array("h")
            samples.frombytes(bytes(plane))
            if samples:
                hi = max(abs(min(samples)), abs(max(samples)))
                if hi > peak:
                    peak = hi
        return peak
    if fmt in ("fltp", "flt"):
        peak = 0
        for plane in frame.planes:
            samples = array.array("f")
            samples.frombytes(bytes(plane))
            if samples:
                hi = int(max(abs(min(samples)), abs(max(samples))) * 32767.0)
                if hi > peak:
                    peak = hi
        return peak
    return 0


def translate_aiortc_answer_sdp(raw_sdp: str, tailscale_ip: str) -> str:
    """
    Translate aiortc's Answer SDP strictly in this test script to match MicLinkRTC boundary rules:
    - Strip non-SHA-256 fingerprints (`sha-384`, `sha-512`), keeping `sha-256`.
    - Strip `a=rtcp:` lines (`a=rtcp:9 IN IP4 0.0.0.0` is redundant with `a=rtcp-mux`).
    - Align bundled media sections to `c=IN IP4 <tailscale_ip>`, validated candidate port,
      `a=recvonly` on `m=audio`, and `a=end-of-candidates`.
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

    conforming_candidates: list[tuple[int, str]] = []
    seen_ports: set[int] = set()
    for sec in sections:
        for line in sec:
            if not line.startswith("a=candidate:"):
                continue
            parts = line[len("a=candidate:"):].split(" ")
            if len(parts) < 8:
                continue
            if (
                parts[1] == "1"
                and parts[2].lower() == "udp"
                and parts[4] == tailscale_ip
                and parts[6].lower() == "typ"
                and parts[7].lower() == "host"
            ):
                port = int(parts[5])
                if port > 0 and port not in seen_ports:
                    seen_ports.add(port)
                    conforming_candidates.append((port, line))

    if not conforming_candidates:
        raise ValueError(f"aiortc Answer produced no UDP host candidate on {tailscale_ip}")
    primary_port = conforming_candidates[0][0]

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
        m_parts[1] = str(primary_port)
        out: list[str] = [" ".join(m_parts)]

        has_c = False
        has_dir = False
        sec_candidates: list[str] = []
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
                    sec_candidates.append(line)
            elif line == "a=end-of-candidates":
                continue
            elif line.startswith("a=altc:") or line.startswith("a=remote-candidates:"):
                continue
            elif is_audio and line in ("a=sendonly", "a=recvonly", "a=sendrecv", "a=inactive"):
                out.append("a=recvonly")
                has_dir = True
            else:
                out.append(line)

        if not has_c:
            out.insert(1, f"c=IN IP4 {tailscale_ip}")
        if is_audio and not has_dir:
            out.append("a=recvonly")
        out.extend(sec_candidates if sec_candidates else [c[1] for c in conforming_candidates])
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
            raise RuntimeError("EOF from macOS signaling peer")
        return json.loads(line.decode("utf-8"))
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass


async def run_all(args: argparse.Namespace) -> int:
    install_tailscale_only_host_filter(args.linux_ip)

    verified = 0
    tone_verified = 0
    ctl_verified = 0
    foreign_pairs = 0
    zero_leak_violations = 0
    failures = 0
    connect_ms_list: list[float] = []
    foreign_details: list[str] = []
    failure_details: list[str] = []

    run_t0 = time.monotonic()

    for idx in range(1, args.count + 1):
        conn_id = f"conn-{idx}"
        t0 = time.monotonic()
        pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))

        audio_frames = 0
        non_silent_frames = 0
        peak_pcm = 0
        ctl_received: list[dict[str, Any]] = []
        ctl_sent = 0
        audio_task: Optional[asyncio.Task[None]] = None
        closed_flag = False

        @pc.on("track")
        def _on_track(track):
            nonlocal audio_task
            if track.kind != "audio":
                return

            async def _consume():
                nonlocal audio_frames, non_silent_frames, peak_pcm
                try:
                    while not closed_flag:
                        frame = await track.recv()
                        pk = compute_frame_peak_pcm(frame)
                        audio_frames += 1
                        if pk > peak_pcm:
                            peak_pcm = pk
                        if pk > 200:
                            non_silent_frames += 1
                except asyncio.CancelledError:
                    raise
                except Exception:
                    pass

            audio_task = asyncio.create_task(_consume())

        @pc.on("datachannel")
        def _on_dc(channel):
            if channel.label != "ctl":
                return

            @channel.on("message")
            def _on_msg(message):
                nonlocal ctl_sent
                if not isinstance(message, str):
                    return
                try:
                    parsed = json.loads(message)
                    ctl_received.append(parsed)
                    if parsed.get("t") == "state" and channel.readyState == "open":
                        ctl_sent += 1
                        reply = json.dumps({
                            "v": 1,
                            "t": "health",
                            "seq": ctl_sent,
                            "ack": int(parsed.get("seq", 0)),
                            "rx": max(1, audio_frames),
                            "selected": True,
                            "output": True,
                        }, separators=(",", ":"))
                        channel.send(reply)
                except Exception:
                    pass

        mac_opened = False
        try:
            # 1. Ask macOS to create a fresh RTCLink.makeSender and prepareOffer()!
            offer_resp = await rpc_call(args.mac_ip, args.mac_port, {
                "cmd": "sender_offer",
                "id": conn_id,
            })
            if not offer_resp.get("ok"):
                failures += 1
                failure_details.append(f"{conn_id}: sender_offer failed: {offer_resp.get('error')}")
                await pc.close()
                continue
            mac_opened = True

            # 2. Linux aiortc applies the macOS Offer and creates strictly Tailscale-only Answer.
            await pc.setRemoteDescription(RTCSessionDescription(sdp=offer_resp["sdp"], type="offer"))
            answer = await pc.createAnswer()
            await pc.setLocalDescription(answer)
            translated_answer = translate_aiortc_answer_sdp(pc.localDescription.sdp, args.linux_ip)

            # 3. macOS applies Answer through untouched strict SDPProcessor.validateRemoteSDP.
            apply_resp = await rpc_call(args.mac_ip, args.mac_port, {
                "cmd": "sender_apply",
                "id": conn_id,
                "sdp": translated_answer,
            })
            if not apply_resp.get("ok"):
                if apply_resp.get("violationCount", 0) > 0 or apply_resp.get("error") == "boundaryViolation":
                    foreign_pairs += 1
                    leaked = apply_resp.get("deliveredCallbacks", -1)
                    if leaked == 0:
                        zero_leak_violations += 1
                    foreign_details.append(f"{conn_id}: during-apply leaked={leaked} pairs={apply_resp.get('mismatchPairs')}")
                else:
                    failures += 1
                    failure_details.append(f"{conn_id}: sender_apply failed: {apply_resp.get('error')}")
                await pc.close()
                continue

            # 4. Wait until macOS reports verified + gate open + ctl open, OR closed on violation/error.
            deadline = time.monotonic() + 8.0
            st: dict[str, Any] = {}
            while time.monotonic() < deadline:
                st = await rpc_call(args.mac_ip, args.mac_port, {"cmd": "sender_status", "id": conn_id})
                if st.get("closed"):
                    break
                if st.get("verified") and st.get("gateOpen") and st.get("ctlOpen"):
                    break
                await asyncio.sleep(0.025)

            if st.get("closed"):
                if st.get("violationCount", 0) > 0 or "boundaryViolation" in st.get("closedReasons", []):
                    foreign_pairs += 1
                    leaked = st.get("deliveredCallbacks", -1)
                    if leaked == 0:
                        zero_leak_violations += 1
                    foreign_details.append(
                        f"{conn_id}: leaked={leaked} pairs={st.get('mismatchPairs')}"
                    )
                else:
                    failures += 1
                    failure_details.append(f"{conn_id}: mac closed={st.get('closedReasons')}")
            elif st.get("verified") and st.get("gateOpen") and st.get("ctlOpen"):
                connect_ms = (time.monotonic() - t0) * 1000.0
                connect_ms_list.append(connect_ms)
                verified += 1

                # Wait for real 440 Hz tone to arrive and decode on Linux + ctl health round-trip!
                tone_deadline = time.monotonic() + 4.0
                got_tone = False
                while time.monotonic() < tone_deadline:
                    st = await rpc_call(args.mac_ip, args.mac_port, {"cmd": "sender_status", "id": conn_id})
                    if st.get("closed"):
                        break
                    if non_silent_frames >= 3 and peak_pcm > 500 and st.get("ctlReceived", 0) >= 1:
                        got_tone = True
                        break
                    await asyncio.sleep(0.04)

                if st.get("closed") and (
                    st.get("violationCount", 0) > 0 or "boundaryViolation" in st.get("closedReasons", [])
                ):
                    verified -= 1
                    foreign_pairs += 1
                    foreign_details.append(f"{conn_id}: mid-call violation pairs={st.get('mismatchPairs')}")
                else:
                    if got_tone:
                        tone_verified += 1
                    if st.get("ctlReceived", 0) >= 1:
                        ctl_verified += 1
                    if not got_tone:
                        failures += 1
                        failure_details.append(
                            f"{conn_id}: verified but tone/ctl incomplete (frames={audio_frames}, nonSilent={non_silent_frames}, peak={peak_pcm}, macCtlRx={st.get('ctlReceived')})"
                        )
            else:
                failures += 1
                failure_details.append(
                    f"{conn_id}: timeout (verified={st.get('verified')}, gate={st.get('gateOpen')}, ctl={st.get('ctlOpen')}, ice={pc.iceConnectionState})"
                )
        except Exception as exc:
            failures += 1
            failure_details.append(f"{conn_id}: exception={exc!r}")
        finally:
            closed_flag = True
            if audio_task is not None:
                audio_task.cancel()
                try:
                    await audio_task
                except (asyncio.CancelledError, Exception):
                    pass
            try:
                await pc.close()
            except Exception:
                pass
            if mac_opened:
                try:
                    await rpc_call(args.mac_ip, args.mac_port, {"cmd": "sender_close", "id": conn_id})
                except Exception:
                    pass

        if idx % 20 == 0 or idx == args.count:
            print(
                f"PROGRESS {idx}/{args.count} verified={verified} tone={tone_verified} foreign={foreign_pairs} zeroLeak={zero_leak_violations} failures={failures}",
                flush=True,
            )

    try:
        await rpc_call(args.mac_ip, args.mac_port, {"cmd": "shutdown"})
    except Exception:
        pass

    elapsed_s = time.monotonic() - run_t0
    s_ms = sorted(connect_ms_list)
    stats = {
        "direction": "macOS offerer (sender) -> linux aiortc answerer",
        "pid": os.getpid(),
        "total": args.count,
        "verified": verified,
        "tone_verified": tone_verified,
        "ctl_verified": ctl_verified,
        "foreign_pairs": foreign_pairs,
        "zero_leak_violations": zero_leak_violations,
        "failures": failures,
        "connect_ms": {
            "min": round(s_ms[0], 1) if s_ms else -1,
            "median": round(s_ms[len(s_ms) // 2], 1) if s_ms else -1,
            "mean": round(sum(s_ms) / len(s_ms), 1) if s_ms else -1,
            "p95": round(s_ms[min(len(s_ms) - 1, int(len(s_ms) * 0.95))], 1) if s_ms else -1,
            "max": round(s_ms[-1], 1) if s_ms else -1,
        },
        "elapsed_s": round(elapsed_s, 2),
        "foreign_details": foreign_details,
        "failure_details": failure_details,
    }
    if args.out:
        with open(args.out, "w") as f:
            json.dump(stats, f, indent=2)

    print(
        f"TWO_NODE_SUMMARY total={args.count} verified={verified} toneVerified={tone_verified} "
        f"ctlVerified={ctl_verified} foreignPairs={foreign_pairs} zeroLeakViolations={zero_leak_violations} "
        f"failures={failures} connectMs=(min:{stats['connect_ms']['min']},median:{stats['connect_ms']['median']},"
        f"mean:{stats['connect_ms']['mean']},p95:{stats['connect_ms']['p95']},max:{stats['connect_ms']['max']}) "
        f"elapsed={stats['elapsed_s']}s",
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
    parser.add_argument("--out", default="")
    args = parser.parse_args()
    sys.exit(asyncio.run(run_all(args)))


if __name__ == "__main__":
    main()
