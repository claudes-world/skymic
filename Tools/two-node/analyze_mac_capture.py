#!/usr/bin/env python3
"""
Parses macOS `tcpdump -i pktap,all -k INP -nn -s 160 -x` output (from a file or stdin `-`)
captured on macOS during the two-node test.

Correlates every packet belonging to the `xctest` process (or touching the peer Tailscale IP)
by interface (`utun4` vs non-`utun4` such as `en0`, `lo0`, etc.) and classifies UDP payloads
into STUN, DTLS, RTP/SRTP/RTCP, or TCP signaling.
"""

import argparse
import json
import re
import struct
import sys
from collections import Counter
from typing import Optional

HEADER_RE = re.compile(
    r"^(\d+:\d+:\d+\.\d+)\s+\(([^,]+),\s+proc\s+([^:)]*):(\d+)(?:,\s+eproc\s+[^)]+)?\)\s+IP\s+"
    r"(\d+\.\d+\.\d+\.\d+)\.(\d+)\s+>\s+(\d+\.\d+\.\d+\.\d+)\.(\d+):\s+(.*)$"
)
HEX_RE = re.compile(r"^\s+0x[0-9a-fA-F]+:\s+([0-9a-fA-F ]+)$")


def classify_udp_bytes(ip_bytes: bytes) -> str:
    if len(ip_bytes) < 28 or (ip_bytes[0] >> 4) != 4 or ip_bytes[9] != 17:
        return "UDP-unknown"
    ihl = (ip_bytes[0] & 0x0F) * 4
    if len(ip_bytes) < ihl + 8:
        return "UDP-short"
    payload = ip_bytes[ihl + 8:]
    if not payload:
        return "UDP-empty"
    b0 = payload[0]
    if b0 <= 3 and len(payload) >= 20 and payload[4:8] == b"\x21\x12\xa4\x42":
        mtype = struct.unpack("!H", payload[0:2])[0]
        if mtype == 0x0001:
            return "STUN-Binding-Req"
        if mtype == 0x0101:
            return "STUN-Binding-Resp"
        return f"STUN-0x{mtype:04x}"
    if 20 <= b0 <= 63:
        return f"DTLS(type={b0})"
    if 128 <= b0 <= 191:
        pt = payload[1] & 0x7F if len(payload) > 1 else -1
        return f"RTP/SRTP/RTCP(pt={pt})"
    return f"UDP-other(b0=0x{b0:02x})"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", required=True, help="Input text file or '-' for stdin")
    parser.add_argument("--peer-ip", required=True, help="Linux peer Tailscale IPv4 address")
    parser.add_argument("--ts-iface", default="utun4")
    parser.add_argument("--pid-file", default="", help="Optional file written with target xctest PID")
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    counts = Counter()
    outside_ts = []
    current = None
    hex_chunks: list[str] = []
    total_headers = 0
    cached_target_pid: Optional[str] = None

    def get_target_pid() -> Optional[str]:
        nonlocal cached_target_pid
        if cached_target_pid is not None:
            return cached_target_pid
        if args.pid_file:
            try:
                with open(args.pid_file, "r") as pf:
                    val = pf.read().strip()
                    if val:
                        cached_target_pid = val
            except OSError:
                pass
        return cached_target_pid

    def flush():
        nonlocal current, hex_chunks
        if current is None:
            return
        ts, iface, proc, pid, src_ip, sport, dst_ip, dport, rest = current
        target_pid = get_target_pid()
        is_test_proc = (proc == "xctest" and (target_pid is None or pid == target_pid))
        touches_peer = (src_ip == args.peer_ip or dst_ip == args.peer_ip)
        if not is_test_proc and not touches_peer:
            current = None
            hex_chunks = []
            return
        if target_pid is not None and proc == "xctest" and pid != target_pid:
            # Unrelated xctest process belonging to another test run on this Mac.
            current = None
            hex_chunks = []
            return
        if proc in ("tailscaled", "sshd-session", "ssh"):
            current = None
            hex_chunks = []
            return
        if sport in ("22", "5353") or dport in ("22", "5353"):
            current = None
            hex_chunks = []
            return

        raw_hex = "".join(hex_chunks).replace(" ", "")
        try:
            ip_bytes = bytes.fromhex(raw_hex)
        except ValueError:
            ip_bytes = b""

        is_udp = "UDP" in rest
        proto = "UDP" if is_udp else "TCP"
        cls = classify_udp_bytes(ip_bytes) if is_udp else "TCP-Signaling"
        key = f"{iface}|{proc}:{pid}|{proto}|{src_ip}->{dst_ip}|{cls}"
        counts[key] += 1

        if iface != args.ts_iface:
            outside_ts.append({
                "ts": ts,
                "iface": iface,
                "proc": f"{proc}:{pid}",
                "proto": proto,
                "src": f"{src_ip}:{sport}",
                "dst": f"{dst_ip}:{dport}",
                "class": cls,
                "detail": rest[:80],
            })

        current = None
        hex_chunks = []

    stream = sys.stdin if args.input == "-" else open(args.input, "r", errors="replace")
    try:
        for line in stream:
            m = HEADER_RE.match(line)
            if m:
                flush()
                total_headers += 1
                current = m.groups()
                hex_chunks = []
            elif current is not None:
                hm = HEX_RE.match(line)
                if hm:
                    hex_chunks.append(hm.group(1))
    finally:
        if stream is not sys.stdin:
            stream.close()
    flush()

    report = {
        "total_ipv4_headers_seen": total_headers,
        "ts_iface": args.ts_iface,
        "peer_ip": args.peer_ip,
        "summary_counts": dict(sorted(counts.items())),
        "outside_ts_count": len(outside_ts),
        "outside_ts_packets": outside_ts[:500],
    }
    with open(args.out, "w") as f:
        json.dump(report, f, indent=2)
    print(f"MAC_CAPTURE_ANALYZED total={total_headers} outside_{args.ts_iface}={len(outside_ts)}")


if __name__ == "__main__":
    main()
