#!/usr/bin/env python3
"""
Linux-side all-interface packet capture using raw AF_PACKET socket (requires root / sudo -n).

Captures packet headers on EVERY Linux interface (tailscale0, eth0, lo, docker*, br-*, etc.)
during the two-node test, classifies WebRTC inner protocols (STUN, DTLS, RTP/SRTP/RTCP, TCP),
and separates Tailscale outer WireGuard (UDP 41641) from any packet between the two test processes
outside `tailscale0`.
"""

import argparse
import json
import signal
import socket
import struct
import sys
import time
from collections import Counter


def classify_udp(payload: bytes, sport: int, dport: int) -> str:
    if sport == 41641 or dport == 41641:
        return "Tailscale-WireGuard-Outer"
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
    parser.add_argument("--linux-ts-ip", required=True, help="Linux Tailscale IPv4 address")
    parser.add_argument("--mac-ts-ip", required=True, help="Mac Tailscale IPv4 address")
    parser.add_argument("--mac-host-ts-ip", default="", help="Optional third Tailscale peer IPv4 to watch")
    parser.add_argument("--sig-port", type=int, default=47699)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    watch_ips = {ip for ip in (args.mac_ts_ip, args.mac_host_ts_ip) if ip}
    stop = False

    def _handle_sig(_signum, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, _handle_sig)
    signal.signal(signal.SIGTERM, _handle_sig)

    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(0x0003))
    sock.settimeout(0.25)

    counts = Counter()
    outside_tailscale_packets = []
    tailscale_foreign_peer_packets = []
    total_seen = 0

    print("LINUX_CAPTURE_READY", flush=True)

    while not stop:
        try:
            raw, addr = sock.recvfrom(65535)
        except socket.timeout:
            continue
        except InterruptedError:
            continue

        total_seen += 1
        ifname = addr[0]
        hatype = addr[3]

        # Extract IPv4 packet depending on link layer (Ethernet hatype=1/772 vs TUN hatype=65534).
        if hatype == 65534 or ifname.startswith("tailscale") or ifname.startswith("tun"):
            ip = raw
        else:
            if len(raw) < 14:
                continue
            ethertype = struct.unpack("!H", raw[12:14])[0]
            if ethertype != 0x0800:
                continue
            ip = raw[14:]

        if len(ip) < 20 or (ip[0] >> 4) != 4:
            continue
        ihl = (ip[0] & 0x0F) * 4
        proto = ip[9]
        if proto not in (6, 17) or len(ip) < ihl + 8:
            continue

        src_ip = socket.inet_ntoa(ip[12:16])
        dst_ip = socket.inet_ntoa(ip[16:20])
        sport, dport = struct.unpack("!HH", ip[ihl:ihl + 4])

        # Ignore SSH management traffic.
        if proto == 6 and (sport == 22 or dport == 22):
            continue

        if proto == 6:
            # Record TCP traffic touching our signaling port or peer IPs.
            if sport != args.sig_port and dport != args.sig_port and src_ip not in watch_ips and dst_ip not in watch_ips:
                continue
            cls = "TCP-Signaling" if (sport == args.sig_port or dport == args.sig_port) else "TCP-Other"
            payload_len = len(ip) - ihl - 20
        else:
            ulen = struct.unpack("!H", ip[ihl + 4:ihl + 6])[0]
            payload = ip[ihl + 8:ihl + ulen]
            payload_len = len(payload)
            cls = classify_udp(payload, sport, dport)

            # Skip unrelated DNS/NTP/WireGuard outer/mDNS on non-tailscale interfaces unless
            # they carry STUN/DTLS/RTP or touch watch_ips or 100.64.0.0/10!
            touches_tailnet = (
                src_ip.startswith("100.") or dst_ip.startswith("100.")
                or src_ip in watch_ips or dst_ip in watch_ips
            )
            if ifname != "tailscale0":
                if cls == "Tailscale-WireGuard-Outer":
                    # Count outer encrypted Tailscale tunnel packets separately (not inner process traffic).
                    counts[f"{ifname}|UDP|outer-wireguard|{cls}"] += 1
                    continue
                if not touches_tailnet and cls not in ("STUN-Binding-Req", "STUN-Binding-Resp") and not cls.startswith("DTLS") and not cls.startswith("RTP/SRTP/RTCP"):
                    continue
                if sport in (53, 5353, 123, 67, 68) or dport in (53, 5353, 123, 67, 68):
                    continue
            else:
                if src_ip not in watch_ips and dst_ip not in watch_ips:
                    continue

        key = f"{ifname}|{'TCP' if proto == 6 else 'UDP'}|{src_ip}->{dst_ip}|{cls}"
        counts[key] += 1

        rec = {
            "ts": round(time.time(), 6),
            "ifname": ifname,
            "proto": "TCP" if proto == 6 else "UDP",
            "src": f"{src_ip}:{sport}",
            "dst": f"{dst_ip}:{dport}",
            "len": payload_len,
            "class": cls,
        }

        if ifname != "tailscale0":
            outside_tailscale_packets.append(rec)
        elif args.mac_host_ts_ip and args.mac_host_ts_ip in (src_ip, dst_ip):
            tailscale_foreign_peer_packets.append(rec)

    sock.close()

    report = {
        "total_packets_seen": total_seen,
        "summary_counts": dict(sorted(counts.items())),
        "outside_tailscale_count": len(outside_tailscale_packets),
        "outside_tailscale_packets": outside_tailscale_packets[:500],
        "tailscale_foreign_peer_count": len(tailscale_foreign_peer_packets),
        "tailscale_foreign_peer_sample": tailscale_foreign_peer_packets[:50],
    }
    with open(args.out, "w") as f:
        json.dump(report, f, indent=2)
    print(f"LINUX_CAPTURE_DONE outside_tailscale={len(outside_tailscale_packets)} foreign_on_ts={len(tailscale_foreign_peer_packets)}", flush=True)


if __name__ == "__main__":
    main()
