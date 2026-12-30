#!/usr/bin/env bash
set -euo pipefail

# Orchestrates the two-node Tailscale test (Linux aiortc peer <-> macOS RTCLink peer)
# with simultaneous all-interface packet capture on both hosts.
#
# Required environment variables:
#   MAC_HOST        SSH host alias or user@host for the macOS peer
#   MAC_REPO_DIR    Path to this repository on the macOS peer
#   LINUX_TS_IP     Tailscale IPv4 address of this Linux host
#   MAC_TS_IP       Tailscale IPv4 address of the macOS peer
# Optional environment variables:
#   AIORTC_PYTHON   Python interpreter with aiortc installed (default: python3)
#   MAC_TS_IFACE    macOS Tailscale utun interface name (default: utun4)
#   SIG_PORT        TCP control port for the test harness (default: 47699)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
AIORTC_PYTHON="${AIORTC_PYTHON:-python3}"
OUT_DIR="${1:-./two-node-run}"
COUNT="${2:-100}"
MODE="${3:-mac-offerer}"  # mac-offerer or mac-answerer
EXTRA_ARGS=("${@:4}")

: "${MAC_HOST:?Set MAC_HOST to the SSH destination of the macOS test host}"
: "${MAC_REPO_DIR:?Set MAC_REPO_DIR to the repository path on the macOS test host}"
: "${LINUX_TS_IP:?Set LINUX_TS_IP to this Linux host's Tailscale IPv4 address}"
: "${MAC_TS_IP:?Set MAC_TS_IP to the macOS host's Tailscale IPv4 address}"
MAC_TS_IFACE="${MAC_TS_IFACE:-utun4}"
SIG_PORT="${SIG_PORT:-47699}"
MAC_LOG_DIR="${MAC_LOG_DIR:-${MAC_REPO_DIR}/logs}"

mkdir -p "$OUT_DIR"

cleanup() {
    if [[ -n "${LINUX_CAP_PID:-}" ]]; then
        sudo -n kill -INT "$LINUX_CAP_PID" 2>/dev/null || true
        wait "$LINUX_CAP_PID" 2>/dev/null || true
    fi
    if [[ -n "${MAC_TEST_PID:-}" ]]; then
        kill -TERM "$MAC_TEST_PID" 2>/dev/null || true
        wait "$MAC_TEST_PID" 2>/dev/null || true
    fi
    ssh "$MAC_HOST" "export PATH=/opt/homebrew/bin:\$PATH; if [ -f '${MAC_LOG_DIR}/mac-tcpdump.pid' ]; then sudo -n kill -INT \$(cat '${MAC_LOG_DIR}/mac-tcpdump.pid') 2>/dev/null || true; fi" || true
}
trap cleanup EXIT

echo "1. Starting Linux all-interface packet capture..."
sudo -n python3 "$SCRIPT_DIR/linux_capture.py" \
    --linux-ts-ip "$LINUX_TS_IP" \
    --mac-ts-ip "$MAC_TS_IP" \
    --sig-port "$SIG_PORT" \
    --out "$OUT_DIR/linux-capture.json" \
    > "$OUT_DIR/linux-capture.log" 2>&1 &
LINUX_CAP_PID=$!

for _ in $(seq 1 20); do
    if grep -q "LINUX_CAPTURE_READY" "$OUT_DIR/linux-capture.log" 2>/dev/null; then
        break
    fi
    sleep 0.2
done
cat "$OUT_DIR/linux-capture.log"

echo "2. Starting macOS pktap all-interface streaming capture (-s 320, no BPF filter)..."
ssh "$MAC_HOST" "export PATH=/opt/homebrew/bin:\$PATH
mkdir -p '${MAC_LOG_DIR}'
rm -f '${MAC_LOG_DIR}/mac-capture.json' '${MAC_LOG_DIR}/mac-pktap.err' '${MAC_LOG_DIR}/mac-tcpdump.pid' '${MAC_LOG_DIR}/mac-analyzer.log' '${MAC_LOG_DIR}/two-node-mac.log' '${MAC_LOG_DIR}/mac-xctest.pid'
( sudo -n sh -c 'tcpdump -i pktap,all -k INP -nn -s 320 -x -l 2>${MAC_LOG_DIR}/mac-pktap.err & TD_PID=\$!; echo \$TD_PID > ${MAC_LOG_DIR}/mac-tcpdump.pid; wait \$TD_PID' 2>/dev/null | python3 '${MAC_REPO_DIR}/Tools/two-node/analyze_mac_capture.py' --input - --peer-ip '${LINUX_TS_IP}' --ts-iface '${MAC_TS_IFACE}' --pid-file '${MAC_LOG_DIR}/mac-xctest.pid' --out '${MAC_LOG_DIR}/mac-capture.json' > '${MAC_LOG_DIR}/mac-analyzer.log' 2>&1 ) </dev/null >/dev/null 2>&1 &
sleep 1
head -n 5 '${MAC_LOG_DIR}/mac-pktap.err'"

echo "3. Starting macOS RTCLink peer on ${MAC_TS_IP}:${SIG_PORT} (mode=${MODE})..."
ssh "$MAC_HOST" "export PATH=/opt/homebrew/bin:\$PATH
cd '${MAC_REPO_DIR}/Packages/MicLinkRTC'
MICLINK_TWO_NODE_LISTEN=${MAC_TS_IP}:${SIG_PORT} MICLINK_TWO_NODE_REMOTE_IP=${LINUX_TS_IP} MICLINK_TWO_NODE_PID_FILE='${MAC_LOG_DIR}/mac-xctest.pid' \
  swift test --filter TwoNodeRunnerTests > '${MAC_LOG_DIR}/two-node-mac.log' 2>&1" &
MAC_TEST_PID=$!

READY=0
for _ in $(seq 1 120); do
    if python3 -c "import socket; s=socket.create_connection(('${MAC_TS_IP}', ${SIG_PORT}), timeout=1); s.sendall(b'{\"cmd\":\"ping\"}\n'); d=s.recv(256); s.close(); assert b'\"ok\":true' in d" 2>/dev/null; then
        READY=1
        echo "MAC_PEER_READY (TCP ping verified on ${MAC_TS_IP}:${SIG_PORT})"
        break
    fi
    if ! kill -0 "$MAC_TEST_PID" 2>/dev/null; then
        break
    fi
    sleep 0.5
done
if [[ "$READY" -ne 1 ]]; then
    ssh "$MAC_HOST" "tail -n 25 '${MAC_LOG_DIR}/two-node-mac.log' 2>/dev/null" || true
    echo "ERROR: macOS RTCLink peer failed to start" >&2
    exit 1
fi

echo "4. Running ${COUNT} connections (mode=${MODE})..."
set +e
if [[ "$MODE" == "mac-answerer" ]]; then
    LINUX_SCRIPT="$SCRIPT_DIR/linux_offerer.py"
else
    LINUX_SCRIPT="$SCRIPT_DIR/linux_answerer_client.py"
fi
"$AIORTC_PYTHON" "$LINUX_SCRIPT" \
    --linux-ip "$LINUX_TS_IP" \
    --mac-ip "$MAC_TS_IP" \
    --mac-port "$SIG_PORT" \
    --count "$COUNT" \
    --out "$OUT_DIR/two-node-results.json" \
    "${EXTRA_ARGS[@]}" \
    | tee "$OUT_DIR/linux-peer.log"
PEER_RC=${PIPESTATUS[0]}
set -e

python3 -c "import socket; s=socket.create_connection(('${MAC_TS_IP}', ${SIG_PORT}), timeout=2); s.sendall(b'{\"cmd\":\"shutdown\"}\n'); s.recv(128); s.close()" 2>/dev/null || true
wait "$MAC_TEST_PID" || true
MAC_TEST_PID=""
sleep 1

echo "5. Stopping packet captures..."
ssh "$MAC_HOST" "export PATH=/opt/homebrew/bin:\$PATH
if [ -f '${MAC_LOG_DIR}/mac-tcpdump.pid' ]; then
    sudo -n kill -INT \$(cat '${MAC_LOG_DIR}/mac-tcpdump.pid') 2>/dev/null || true
fi
for _ in \$(seq 1 40); do
    if [ -s '${MAC_LOG_DIR}/mac-capture.json' ]; then break; fi
    sleep 0.25
done
cat '${MAC_LOG_DIR}/mac-analyzer.log' 2>/dev/null || true"

sudo -n kill -INT "$LINUX_CAP_PID" || true
wait "$LINUX_CAP_PID" || true
LINUX_CAP_PID=""

echo "6. Fetching macOS logs..."
scp -q "${MAC_HOST}:${MAC_LOG_DIR}/mac-capture.json" "$OUT_DIR/mac-capture.json"
scp -q "${MAC_HOST}:${MAC_LOG_DIR}/two-node-mac.log" "$OUT_DIR/two-node-mac.log"
echo "Done. Results in $OUT_DIR"
exit "$PEER_RC"
