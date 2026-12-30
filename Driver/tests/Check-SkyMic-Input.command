#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# One-click SkyMic microphone input loopback check (440 Hz Left / 880 Hz Right
# across 48 -> 44.1 -> 96 -> 48 kHz) for the Mac owner.
# Never modifies default audio devices or macOS privacy settings.
set -euo pipefail

export PATH="/opt/homebrew/bin:$PATH"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$SCRIPT_DIR/Driver/tests/skymic_live_verify.c"
if [ ! -f "$SRC" ]; then
    SRC="$SCRIPT_DIR/skymic_live_verify.c"
fi

echo "=== SkyMic Authorized Input Check (440 Hz Left / 880 Hz Right, 48/44.1/96/48 kHz) ==="
echo "Source: $SRC"
echo ""

TMP_DIR="$(mktemp -d)"
cleanup() {
    python3 -c 'import pathlib,shutil,sys; shutil.rmtree(pathlib.Path(sys.argv[1]), ignore_errors=True)' "$TMP_DIR"
}
trap cleanup EXIT

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
BIN="$TMP_DIR/skymic_live_verify"
xcrun clang -isysroot "$SDK_PATH" -O2 -Wall -Wextra \
    -framework AVFoundation -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -framework Foundation \
    -lobjc "$SRC" -o "$BIN"

set +e
"$BIN" --inspect
INSPECT_RC=$?
echo ""
"$BIN" --check-input 16
RC=$?
set -e

echo ""
case "$RC" in
    0) echo ">>> SKYMIC INPUT CHECK: PASS (440 Hz L / 880 Hz R verified across 48/44.1/96/48 kHz) <<<" ;;
    3) echo ">>> SKYMIC INPUT CHECK: INPUT NOT PROVEN (exit 3 — macOS denied or withheld microphone access for Terminal) <<<" ;;
    *) echo ">>> SKYMIC INPUT CHECK: FAIL (inspect=$INSPECT_RC, check=$RC) <<<" ;;
esac
echo ""
read -r -p "Press Enter to close..." _ || true
exit "$RC"
