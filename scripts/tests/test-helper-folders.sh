#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Tests folder safety, quarantine removal, stop-app, and Core Audio probe logic for skymic-pkg-helper using isolated test folders on macOS
# (never touches /Applications, /Library/Audio/Plug-Ins/HAL, or real coreaudiod).
# Requires sudo for real root/admin/non-admin chown verification.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# Use an owners-enabled volume (/private/tmp by default) so real root/admin/nobody chown works.
WORK_DIR="${1:-/private/tmp/skymic-helper-folder-tests-$$}"
HELPER_SRC="$REPO_ROOT/Driver/installer/skymic-pkg-helper.c"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
ADMIN_USER="${SUDO_USER:-$(id -un)}"

cleanup_work() {
    pkill -9 -f "$WORK_DIR/fake-coreaudiod" 2>/dev/null || true
    pkill -9 -f "$WORK_DIR/dummy-app" 2>/dev/null || true
    sudo python3 - "$WORK_DIR" <<'PY'
import pathlib, shutil, sys
p = pathlib.Path(sys.argv[1])
if p.exists():
    shutil.rmtree(p, ignore_errors=True)
PY
}
trap cleanup_work EXIT
cleanup_work
mkdir -p "$WORK_DIR"

PROD_BIN="$WORK_DIR/skymic-pkg-helper-prod"
TEST_BIN="$WORK_DIR/skymic-pkg-helper-test"

xcrun clang -arch arm64 -arch x86_64 -isysroot "$SDK_PATH" -mmacosx-version-min=14.0 \
    -Os -Wall -Wextra -Werror -framework CoreAudio -framework CoreFoundation \
    -o "$PROD_BIN" "$HELPER_SRC"
strip -x "$PROD_BIN"

# Production binary must contain zero SKYMIC_TEST_ hooks.
if strings - "$PROD_BIN" | grep -q "SKYMIC_TEST_"; then
    echo "FAIL: Production helper binary contains test hook strings!" >&2
    exit 1
fi
echo "[helper-test] PASS: production binary universal & free of test hooks"

xcrun clang -isysroot "$SDK_PATH" -mmacosx-version-min=14.0 \
    -O1 -g -Wall -Wextra -Werror -DSKYMIC_HELPER_TEST \
    -framework CoreAudio -framework CoreFoundation \
    -o "$TEST_BIN" "$HELPER_SRC"

ROOT="$WORK_DIR/root"
APPS="$ROOT/Applications"
HAL="$ROOT/Library/Audio/Plug-Ins/HAL"
SENTINEL_DIR="$WORK_DIR/sentinels"
mkdir -p "$APPS" "$HAL" "$SENTINEL_DIR"
sudo chown -R root:wheel "$ROOT"
sudo chmod 755 "$ROOT" "$ROOT/Library" "$ROOT/Library/Audio" "$ROOT/Library/Audio/Plug-Ins" "$HAL"
sudo chown root:admin "$APPS"
sudo chmod 775 "$APPS"

make_bundle() {
    local dst="$1" bid="$2" ver="$3" bld="$4" owner="$5"
    sudo python3 - "$dst" "$bid" "$ver" "$bld" <<'PY'
import pathlib, plistlib, shutil, sys
dst = pathlib.Path(sys.argv[1])
if dst.exists() or dst.is_symlink():
    if dst.is_symlink() or dst.is_file(): dst.unlink()
    else: shutil.rmtree(dst)
(dst / "Contents" / "MacOS").mkdir(parents=True)
(dst / "Contents" / "Resources").mkdir(parents=True)
with open(dst / "Contents" / "Info.plist", "wb") as f:
    plistlib.dump({
        "CFBundleExecutable": "SkyMic",
        "CFBundleIdentifier": sys.argv[2],
        "CFBundleShortVersionString": sys.argv[3],
        "CFBundleVersion": sys.argv[4],
    }, f)
exe = dst / "Contents" / "MacOS" / "SkyMic"
exe.write_bytes(f"skymic-exec:{sys.argv[2]}:{sys.argv[3]}:{sys.argv[4]}\n".encode("utf-8"))
exe.chmod(0o755)
(dst / "Contents" / "Resources" / "payload.txt").write_text("ok\n", encoding="utf-8")
PY
    sudo chown -R "$owner" "$dst"
    sudo chmod -R go-w "$dst"
}

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

clean_dest() {
    sudo python3 - "$1" <<'PY'
import pathlib, shutil, sys
p = pathlib.Path(sys.argv[1])
if p.is_symlink() or p.is_file() or p.is_fifo():
    p.unlink()
elif p.exists():
    shutil.rmtree(p)
PY
}

RUN_H=(sudo env SKYMIC_TEST_ROOT="$ROOT")

expect_fail() {
    local label="$1"; shift
    set +e
    local out
    out="$(perl -e 'alarm 15; exec @ARGV or die "exec failed: $!\n"' "$@" 2>&1)"
    local rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        echo "FAIL [$label]: expected failure, got exit 0: $out" >&2
        exit 1
    fi
    echo "[helper-test] PASS ($label, rc=$rc): $(printf '%s' "$out" | head -n 1)"
}

expect_ok() {
    local label="$1"; shift
    local out
    out="$(perl -e 'alarm 15; exec @ARGV or die "exec failed: $!\n"' "$@" 2>&1)"
    echo "[helper-test] PASS ($label): $(printf '%s' "$out" | head -n 1)"
}

# 1. Ownership rules: driver requires root only; app allows root or admin; nobody refused for both.
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.1" "1" "root:wheel"
expect_ok "driver-root-remove" "${RUN_H[@]}" "$TEST_BIN" remove-bundle driver
[ ! -e "$HAL/SkyMic.driver" ]

make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.1" "1" "${ADMIN_USER}:admin"
expect_fail "driver-admin-owner-refused" "${RUN_H[@]}" "$TEST_BIN" remove-bundle driver
[ -d "$HAL/SkyMic.driver" ]
clean_dest "$HAL/SkyMic.driver"

make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.1" "1" "nobody:nogroup"
expect_fail "driver-nobody-owner-refused" "${RUN_H[@]}" "$TEST_BIN" preflight-install 0.1.2 2
clean_dest "$HAL/SkyMic.driver"

make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.1" "1" "root:wheel"
expect_ok "app-root-remove" "${RUN_H[@]}" "$TEST_BIN" remove-bundle app
[ ! -e "$APPS/SkyMic.app" ]

make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.1" "1" "${ADMIN_USER}:admin"
expect_ok "app-admin-remove" "${RUN_H[@]}" "$TEST_BIN" remove-bundle app
[ ! -e "$APPS/SkyMic.app" ]

make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.1" "1" "nobody:nogroup"
expect_fail "app-nobody-forged-id-refused" "${RUN_H[@]}" "$TEST_BIN" remove-bundle app
[ -d "$APPS/SkyMic.app" ]
clean_dest "$APPS/SkyMic.app"

# 2. World-writable, foreign ID, symlink, dangling symlink, linked Info.plist, FIFO Info.plist, fake mount.
make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.1" "1" "root:wheel"
sudo chmod 777 "$APPS/SkyMic.app"
expect_fail "world-writable-dir-refused" "${RUN_H[@]}" "$TEST_BIN" remove-bundle app
clean_dest "$APPS/SkyMic.app"

make_bundle "$APPS/SkyMic.app" "com.foreign.other" "0.1.1" "1" "root:wheel"
expect_fail "foreign-id-refused" "${RUN_H[@]}" "$TEST_BIN" remove-bundle app
clean_dest "$APPS/SkyMic.app"

echo "keep" > "$SENTINEL_DIR/target.txt"
sudo ln -s "$SENTINEL_DIR" "$APPS/SkyMic.app"
expect_fail "live-symlink-refused" "${RUN_H[@]}" "$TEST_BIN" remove-bundle app
[ -f "$SENTINEL_DIR/target.txt" ]
clean_dest "$APPS/SkyMic.app"

sudo ln -s "$SENTINEL_DIR/does-not-exist" "$HAL/SkyMic.driver"
expect_fail "dangling-symlink-refused" "${RUN_H[@]}" "$TEST_BIN" preflight-install 0.1.1 1
clean_dest "$HAL/SkyMic.driver"

# FIFO at Contents/Info.plist must fail immediately without blocking!
sudo mkdir -p "$HAL/SkyMic.driver/Contents"
sudo mkfifo "$HAL/SkyMic.driver/Contents/Info.plist"
sudo chown -R root:wheel "$HAL/SkyMic.driver"
expect_fail "fifo-info-plist-nonblocking-refused" "${RUN_H[@]}" "$TEST_BIN" preflight-uninstall
clean_dest "$HAL/SkyMic.driver"

# Cross-volume / mounted directory inside bundle refused without deleting!
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.1" "1" "root:wheel"
sudo mkdir -p "$HAL/SkyMic.driver/Contents/mounted_vol"
sudo chown root:wheel "$HAL/SkyMic.driver/Contents/mounted_vol"
expect_fail "cross-volume-mount-refused" sudo env SKYMIC_TEST_ROOT="$ROOT" SKYMIC_TEST_FAKE_MOUNT="mounted_vol" \
    "$TEST_BIN" remove-bundle driver
[ -d "$HAL/SkyMic.driver/Contents/mounted_vol" ]
clean_dest "$HAL/SkyMic.driver"

# 3. Quarantine race: swap valid driver with foreign dir right before rename -> re-check fails -> renamed back!
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.1" "1" "root:wheel"
FOREIGN_STAGE="$WORK_DIR/foreign-swap"
mkdir -p "$FOREIGN_STAGE/Contents"
echo "precious-foreign" > "$FOREIGN_STAGE/sentinel.txt"
sudo chown -R root:wheel "$FOREIGN_STAGE"
SWAP_CMD="mv '$HAL/SkyMic.driver' '$WORK_DIR/orig-moved' && mv '$FOREIGN_STAGE' '$HAL/SkyMic.driver'"
expect_fail "quarantine-race-rename-back" sudo env SKYMIC_TEST_ROOT="$ROOT" SKYMIC_TEST_PRE_RENAME_CMD="$SWAP_CMD" \
    "$TEST_BIN" remove-bundle driver
[ -f "$HAL/SkyMic.driver/sentinel.txt" ]
[ "$(cat "$HAL/SkyMic.driver/sentinel.txt")" = "precious-foreign" ]
[ -z "$(find "$HAL" -maxdepth 1 -name '.skymic-rm-*')" ]
echo "[helper-test] PASS (quarantine race restored foreign sentinel and left 0 temp dirs)"
clean_dest "$HAL/SkyMic.driver"
clean_dest "$WORK_DIR/orig-moved"

# 3b. Quarantine race with TWO VALID bundles of the same ID:
# Must detect st_dev/st_ino mismatch, restore replacement via RENAME_EXCL, fail, and delete NEITHER tree!
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.1" "1" "root:wheel"
sudo sh -c "echo 'original-valid' > '$HAL/SkyMic.driver/Contents/Resources/sentinel-orig.txt'"
VALID_SWAP="$WORK_DIR/valid-swap"
make_bundle "$VALID_SWAP" "do.claude.skymic.driver" "0.1.1" "1" "root:wheel"
sudo sh -c "echo 'replacement-valid' > '$VALID_SWAP/Contents/Resources/sentinel-replacement.txt'"
SWAP_VALID_CMD="mv '$HAL/SkyMic.driver' '$WORK_DIR/orig-valid' && mv '$VALID_SWAP' '$HAL/SkyMic.driver'"
expect_fail "quarantine-race-two-valid-same-id" sudo env SKYMIC_TEST_ROOT="$ROOT" SKYMIC_TEST_PRE_RENAME_CMD="$SWAP_VALID_CMD" \
    "$TEST_BIN" remove-bundle driver
[ -f "$HAL/SkyMic.driver/Contents/Resources/sentinel-replacement.txt" ]
[ "$(cat "$HAL/SkyMic.driver/Contents/Resources/sentinel-replacement.txt")" = "replacement-valid" ]
[ -f "$WORK_DIR/orig-valid/Contents/Resources/sentinel-orig.txt" ]
[ "$(cat "$WORK_DIR/orig-valid/Contents/Resources/sentinel-orig.txt")" = "original-valid" ]
[ -z "$(find "$HAL" -maxdepth 1 -name '.skymic-rm-*')" ]
echo "[helper-test] PASS (two valid same-ID bundles: inode mismatch detected, RENAME_EXCL restored replacement, neither deleted)"
clean_dest "$HAL/SkyMic.driver"
clean_dest "$WORK_DIR/orig-valid"

# 4. Exact-path stop-app (all users, sibling untouched, SIGKILL escalation, surviving-process failure).
DUMMY_SRC="$WORK_DIR/dummy.c"
cat > "$DUMMY_SRC" <<'EOF'
#include <signal.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "ignore-term")) signal(SIGTERM, SIG_IGN);
    for (;;) pause();
}
EOF
DUMMY_DIR="$WORK_DIR/dummy-app/Contents/MacOS"
mkdir -p "$DUMMY_DIR"
xcrun clang -isysroot "$SDK_PATH" "$DUMMY_SRC" -o "$DUMMY_DIR/SkyMic"
cp "$DUMMY_DIR/SkyMic" "$DUMMY_DIR/OtherTool"

"$DUMMY_DIR/SkyMic" ignore-term &
PID_APP=$!
"$DUMMY_DIR/OtherTool" &
PID_OTHER=$!
sleep 0.2
expect_ok "stop-app-exact-and-sigkill" sudo env SKYMIC_TEST_APP_EXEC="$DUMMY_DIR/SkyMic" "$TEST_BIN" stop-app
if kill -0 "$PID_APP" 2>/dev/null; then echo "FAIL: SkyMic dummy still alive" >&2; exit 1; fi
if ! kill -0 "$PID_OTHER" 2>/dev/null; then echo "FAIL: Sibling OtherTool was killed!" >&2; exit 1; fi
kill -9 "$PID_OTHER" 2>/dev/null || true
wait "$PID_OTHER" 2>/dev/null || true
echo "[helper-test] PASS (exact path stopped SIGTERM-ignoring app; sibling OtherTool untouched)"

# Unkillable/surviving process (run dummy as root, call stop-app without sudo -> EPERM -> clear failure!)
sudo "$DUMMY_DIR/SkyMic" &
sleep 0.3
expect_fail "stop-app-surviving-process-fails" env SKYMIC_TEST_APP_EXEC="$DUMMY_DIR/SkyMic" "$TEST_BIN" stop-app
sudo env SKYMIC_TEST_APP_EXEC="$DUMMY_DIR/SkyMic" "$TEST_BIN" stop-app
echo "[helper-test] PASS (surviving process fails clearly; root stop-app clears it)"

# 5. Bounded child probe + nonblocking reaping + plug-in sign-of-life & flood logic.
expect_fail "probe-bounded-hang-killed-and-reaped" env SKYMIC_TEST_PROBE_CMD="exec perl -e 'sleep 30' -- skymic-probe-hang-sentinel" \
    "$TEST_BIN" probe-bounded 300
if pgrep -f "skymic-probe-hang-sentinel" >/dev/null 2>&1; then
    echo "FAIL: timed-out probe child still running!" >&2
    exit 1
fi
echo "[helper-test] PASS (hanging probe killed and nonblock-reaped)"

expect_fail "expect-absent-rejects-unknown" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=UNKNOWN PLUGINS=18'; exit 3" \
    "$TEST_BIN" restart-coreaudiod expect-absent 2
expect_fail "expect-absent-rejects-present-not-ready" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=PRESENT_NOT_READY PLUGINS=18'; exit 1" \
    "$TEST_BIN" restart-coreaudiod expect-absent 2
expect_fail "expect-absent-rejects-low-plugin-count-0" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=ABSENT PLUGINS=0'; exit 2" \
    "$TEST_BIN" restart-coreaudiod expect-absent 2
expect_fail "expect-absent-rejects-low-plugin-count-1" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=ABSENT PLUGINS=1'; exit 2" \
    "$TEST_BIN" restart-coreaudiod expect-absent 2
expect_fail "expect-absent-rejects-missing-plugin-count" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="exit 2" \
    "$TEST_BIN" restart-coreaudiod expect-absent 2
expect_fail "expect-present-rejects-present-not-ready" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=PRESENT_NOT_READY PLUGINS=18'; exit 1" \
    "$TEST_BIN" restart-coreaudiod expect-present 2

# 3 identical fresh reads ~1s apart with 2 <= PLUGINS < 200 succeed for absent and present.
T0="$(python3 -c 'import time; print(time.time())')"
expect_ok "expect-absent-accepts-3-stable-reads" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=ABSENT PLUGINS=18'; exit 2" \
    "$TEST_BIN" restart-coreaudiod expect-absent 6
T1="$(python3 -c 'import time; print(time.time())')"
python3 - "$T0" "$T1" <<'PY'
import sys
dt = float(sys.argv[2]) - float(sys.argv[1])
assert dt >= 1.8, f"Expected ~2s across 3 reads 1s apart, got {dt:.2f}s"
print(f"[helper-test] PASS (3 fresh absent reads spaced across {dt:.2f}s)")
PY

expect_ok "expect-present-accepts-3-stable-reads" env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=READY PLUGINS=18'; exit 0" \
    "$TEST_BIN" restart-coreaudiod expect-present 6

# Unstable flapping plug-in count in BOTH phases (19,18,19,18 and 18,19,18,19) fails (rc=1, not flooded).
for phase in "19-18" "18-19"; do
    for mode in expect-absent expect-present; do
        FLAP_FILE="$WORK_DIR/flap-${phase}-${mode}.cnt"; echo 0 > "$FLAP_FILE"
        if [ "$phase" = "19-18" ]; then EXPR='18 + n % 2'; else EXPR='18 + (n - 1) % 2'; fi
        set +e
        FLAP_OUT="$(env SKYMIC_TEST_SKIP_DAEMON_KILL=1 SKYMIC_TEST_PROBE_CMD="n=\$(cat '$FLAP_FILE'); n=\$((n+1)); echo \$n > '$FLAP_FILE'; echo DEVICE=ABSENT PLUGINS=\$((${EXPR})); exit 2" \
            "$TEST_BIN" restart-coreaudiod "$mode" 4 2>&1)"
        FLAP_RC=$?
        set -e
        [ "$FLAP_RC" -eq 1 ] && ! printf '%s\n' "$FLAP_OUT" | grep -q "overloaded" || {
            echo "FAIL: flapping ($phase, $mode) expected rc=1 without overload, got rc=$FLAP_RC ($FLAP_OUT)" >&2; exit 1
        }
    done
done
echo "[helper-test] PASS (alternating plug-ins fail in both phases 19-18 and 18-19 for absent & present)"

# Transient sequence: 16, 18, 20, 19 and then timeouts with absent device under expect-present must fail (rc=1, not flooded).
SEQ_FILE="$WORK_DIR/seq16182019.cnt"; echo 0 > "$SEQ_FILE"
set +e
SEQ_OUT="$(env SKYMIC_TEST_SKIP_DAEMON_KILL=1 SKYMIC_TEST_CHILD_MS=500 \
    SKYMIC_TEST_PROBE_CMD="n=\$(cat '$SEQ_FILE'); n=\$((n+1)); echo \$n > '$SEQ_FILE'; case \$n in 1) echo 'DEVICE=ABSENT PLUGINS=16'; exit 2;; 2) echo 'DEVICE=ABSENT PLUGINS=18'; exit 2;; 3) echo 'DEVICE=ABSENT PLUGINS=20'; exit 2;; 4) echo 'DEVICE=ABSENT PLUGINS=19'; exit 2;; *) exec perl -e 'sleep 30';; esac" \
    "$TEST_BIN" restart-coreaudiod expect-present 7 2>&1)"
SEQ_RC=$?
set -e
[ "$SEQ_RC" -eq 1 ] && ! printf '%s\n' "$SEQ_OUT" | grep -q "overloaded" && [ "$(cat "$SEQ_FILE")" -ge 6 ] || {
    echo "FAIL: 16,18,20,19+timeouts expected rc=1 without overload and >=6 probes, got rc=$SEQ_RC n=$(cat "$SEQ_FILE") ($SEQ_OUT)" >&2; exit 1
}
echo "[helper-test] PASS (16, 18, 20, 19 then timeouts with absent device fails rc=1, not flooded)"

# Normal boot growth (12 -> 18 -> 18 -> 18) with missing SkyMic in expect-present must fail (rc=1, not flooded).
BOOT_FILE="$WORK_DIR/boot.cnt"; echo 0 > "$BOOT_FILE"
set +e
BOOT_OUT="$(env SKYMIC_TEST_SKIP_DAEMON_KILL=1 SKYMIC_TEST_PROBE_CMD="n=\$(cat '$BOOT_FILE'); n=\$((n+1)); echo \$n > '$BOOT_FILE'; if [ \$n -eq 1 ]; then p=12; else p=18; fi; echo DEVICE=ABSENT PLUGINS=\$p; exit 2" \
    "$TEST_BIN" restart-coreaudiod expect-present 5 2>&1)"
BOOT_RC=$?
set -e
[ "$BOOT_RC" -eq 1 ] || { echo "FAIL: settled boot with missing device expected rc=1, got $BOOT_RC ($BOOT_OUT)" >&2; exit 1; }
echo "[helper-test] PASS (settled boot with missing device fails rc=1, not misclassified as flooded)"

# Sub-200 growth at deadline (20 -> 30 -> 40 -> ...) is NO LONGER flooded: must fail with rc=1.
GROW_FILE="$WORK_DIR/grow.cnt"; echo 10 > "$GROW_FILE"
set +e
GROW_OUT="$(env SKYMIC_TEST_SKIP_DAEMON_KILL=1 SKYMIC_TEST_PROBE_CMD="n=\$(cat '$GROW_FILE'); n=\$((n+10)); echo \$n > '$GROW_FILE'; echo DEVICE=ABSENT PLUGINS=\$n; exit 2" \
    "$TEST_BIN" restart-coreaudiod expect-absent 4 2>&1)"
GROW_RC=$?
set -e
[ "$GROW_RC" -eq 1 ] && ! printf '%s\n' "$GROW_OUT" | grep -q "overloaded" || {
    echo "FAIL: sub-200 growing-at-deadline expected rc=1 without overload, got rc=$GROW_RC: $GROW_OUT" >&2; exit 1
}
echo "[helper-test] PASS (sub-200 growing plug-in list at deadline fails rc=1, not flooded)"

# Boundary: PLUGINS=199 even with exit 4 is NOT flooded (must fail rc=1).
set +e
B199_OUT="$(env SKYMIC_TEST_SKIP_DAEMON_KILL=1 SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=FLOODED PLUGINS=199'; exit 4" \
    "$TEST_BIN" restart-coreaudiod expect-present 3 2>&1)"
B199_RC=$?
set -e
[ "$B199_RC" -eq 1 ] && ! printf '%s\n' "$B199_OUT" | grep -q "overloaded" || {
    echo "FAIL: PLUGINS=199 expected rc=1 without overload, got rc=$B199_RC: $B199_OUT" >&2; exit 1
}
echo "[helper-test] PASS (PLUGINS=199 is not flooded; fails rc=1)"

# Flooded (>= 200) -> returns rc=4 (PROBE_FLOODED) with the exact clear log line.
set +e
FLD_OUT="$(env SKYMIC_TEST_SKIP_DAEMON_KILL=1 SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=FLOODED PLUGINS=200'; exit 4" \
    "$TEST_BIN" restart-coreaudiod expect-present 5 2>&1)"
FLD_RC=$?
set -e
[ "$FLD_RC" -eq 4 ] && printf '%s\n' "$FLD_OUT" | grep -qxF "macOS audio is overloaded by another system service. Restart your Mac to finish." || {
    echo "FAIL: flooded >=200 expected rc=4 + message, got rc=$FLD_RC: $FLD_OUT" >&2; exit 1
}
echo "[helper-test] PASS (flooded >=200 returns rc=4 with exact log line)"

# Child probe cap: 25s child limit / 75s total limit — a 12s first probe (> old 10s cap) reports flooded under default limits.
T0="$(python3 -c 'import time; print(time.time())')"
set +e
SLOW_OUT="$(perl -e 'alarm 45; exec @ARGV or die $!' env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="sleep 12; echo 'DEVICE=FLOODED PLUGINS=4096'; exit 4" \
    "$TEST_BIN" restart-coreaudiod expect-present 2>&1)"
SLOW_RC=$?
set -e
T1="$(python3 -c 'import time; print(time.time())')"
[ "$SLOW_RC" -eq 4 ] && printf '%s\n' "$SLOW_OUT" | grep -qxF "macOS audio is overloaded by another system service. Restart your Mac to finish." || {
    echo "FAIL: 12s flooded probe expected rc=4 + overload message, got rc=$SLOW_RC: $SLOW_OUT" >&2; exit 1
}
python3 - "$T0" "$T1" <<'PY'
import sys
dt = float(sys.argv[2]) - float(sys.argv[1])
assert 11.5 <= dt <= 20.0, f"Expected ~12s for 12s slow flooded probe, got {dt:.2f}s"
print(f"[helper-test] PASS (12s slow flooded probe succeeded under 25s child / 75s total limits in {dt:.2f}s)")
PY

# Child probe cap: first probe hanging >25s is killed at 25s child cap and second probe succeeds within default 75s limit.
CAP_FILE="$WORK_DIR/cap25.cnt"; echo 0 > "$CAP_FILE"
T0="$(python3 -c 'import time; print(time.time())')"
set +e
CAP_OUT="$(perl -e 'alarm 60; exec @ARGV or die $!' env SKYMIC_TEST_SKIP_DAEMON_KILL=1 \
    SKYMIC_TEST_PROBE_CMD="n=\$(cat '$CAP_FILE'); n=\$((n+1)); echo \$n > '$CAP_FILE'; if [ \$n -eq 1 ]; then exec perl -e 'sleep 60' -- skymic-child25-sentinel; fi; echo 'DEVICE=FLOODED PLUGINS=4096'; exit 4" \
    "$TEST_BIN" restart-coreaudiod expect-present 2>&1)"
CAP_RC=$?
set -e
T1="$(python3 -c 'import time; print(time.time())')"
[ "$CAP_RC" -eq 4 ] && printf '%s\n' "$CAP_OUT" | grep -qxF "macOS audio is overloaded by another system service. Restart your Mac to finish." || {
    echo "FAIL: 25s child cap retry expected rc=4 + overload message, got rc=$CAP_RC: $CAP_OUT" >&2; exit 1
}
if pgrep -f "skymic-child25-sentinel" >/dev/null 2>&1; then
    echo "FAIL: 25s timed-out probe child still running!" >&2; exit 1
fi
python3 - "$T0" "$T1" <<'PY'
import sys
dt = float(sys.argv[2]) - float(sys.argv[1])
assert 24.5 <= dt <= 35.0, f"Expected ~25.5s for 25s child cap + retry, got {dt:.2f}s"
print(f"[helper-test] PASS (hanging child killed at 25s cap and retried within 75s total limit in {dt:.2f}s)")
PY

# 5b. Real SIGTERM -> 5s grace -> identity recheck -> SIGKILL + daemon replacement detection.
DAEMON_SRC="$WORK_DIR/fake_daemon.c"
cat > "$DAEMON_SRC" <<'EOF'
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static const char *g_log = NULL;
static void on_term(int sig) {
    (void)sig;
    if (g_log) { FILE *f = fopen(g_log, "a"); if (f) { fprintf(f, "TERM:%d\n", (int)getpid()); fclose(f); } }
    _exit(0);
}
int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "survivor";
    g_log = argc > 2 ? argv[2] : NULL;
    if (!strcmp(mode, "ignore-term")) signal(SIGTERM, SIG_IGN);
    else signal(SIGTERM, on_term);
    for (;;) pause();
}
EOF
FAKE_DAEMON="$WORK_DIR/fake-coreaudiod"
xcrun clang -isysroot "$SDK_PATH" "$DAEMON_SRC" -o "$FAKE_DAEMON"

# 5b-1: Graceful SIGTERM -> old exits quickly, replacement spawns, never signaled, 3 reads pass!
LOG_G="$WORK_DIR/graceful.log"; : > "$LOG_G"
"$FAKE_DAEMON" graceful "$LOG_G" &
OLD_G=$!
( while kill -0 "$OLD_G" 2>/dev/null; do sleep 0.05; done; exec "$FAKE_DAEMON" survivor "$LOG_G" ) &
SUP_G=$!
sleep 0.2
T0="$(python3 -c 'import time; print(time.time())')"
expect_ok "restart-sigterm-graceful" env SKYMIC_TEST_DAEMON_EXEC="$FAKE_DAEMON" \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=READY PLUGINS=18'; exit 0" \
    "$TEST_BIN" restart-coreaudiod expect-present 12
T1="$(python3 -c 'import time; print(time.time())')"
grep -qx "TERM:$OLD_G" "$LOG_G"
! grep -qv "TERM:$OLD_G" "$LOG_G"
python3 - "$T0" "$T1" <<'PY'
import sys
dt = float(sys.argv[2]) - float(sys.argv[1])
assert dt < 4.5, f"Graceful SIGTERM should not wait 5s grace period (took {dt:.2f}s)"
print(f"[helper-test] PASS (graceful SIGTERM exited without SIGKILL in {dt:.2f}s; replacement untouched)")
PY
kill -9 "$SUP_G" 2>/dev/null || true; wait "$SUP_G" 2>/dev/null || true
pkill -9 -f "$FAKE_DAEMON" 2>/dev/null || true

# 5b-2: Ignores SIGTERM -> waits 5s grace -> rechecks identity -> SIGKILL -> replacement untouched!
LOG_K="$WORK_DIR/kill.log"; : > "$LOG_K"
"$FAKE_DAEMON" ignore-term "$LOG_K" &
OLD_K=$!
( while kill -0 "$OLD_K" 2>/dev/null; do sleep 0.05; done; exec "$FAKE_DAEMON" survivor "$LOG_K" ) &
SUP_K=$!
sleep 0.2
T0="$(python3 -c 'import time; print(time.time())')"
expect_ok "restart-sigterm-then-5s-sigkill" env SKYMIC_TEST_DAEMON_EXEC="$FAKE_DAEMON" \
    SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=READY PLUGINS=18'; exit 0" \
    "$TEST_BIN" restart-coreaudiod expect-present 15
T1="$(python3 -c 'import time; print(time.time())')"
[ ! -s "$LOG_K" ] || { echo "FAIL: replacement daemon was signaled: $(cat "$LOG_K")" >&2; exit 1; }
python3 - "$T0" "$T1" <<'PY'
import sys
dt = float(sys.argv[2]) - float(sys.argv[1])
assert dt >= 6.8, f"Expected >=5s grace + ~2s 3-read settle, got {dt:.2f}s"
print(f"[helper-test] PASS (SIGTERM ignored -> 5s grace -> SIGKILL -> 3 stable reads in {dt:.2f}s; replacement untouched)")
PY
kill -9 "$SUP_K" 2>/dev/null || true; wait "$SUP_K" 2>/dev/null || true
pkill -9 -f "$FAKE_DAEMON" 2>/dev/null || true

# 5b-3: Replacement daemon replaced mid-verification -> helper detects PID change and FAILS!
LOG_R="$WORK_DIR/replace.log"; : > "$LOG_R"
PID2_FILE="$WORK_DIR/pid2.txt"; : > "$PID2_FILE"
"$FAKE_DAEMON" graceful "$LOG_R" &
OLD_R=$!
( while kill -0 "$OLD_R" 2>/dev/null; do sleep 0.05; done; "$FAKE_DAEMON" survivor "$LOG_R" & echo $! > "$PID2_FILE"; wait ) &
SUP_R=$!
sleep 0.2
CNT_R="$WORK_DIR/rep.cnt"; echo 0 > "$CNT_R"
PROBE_KILL_REP="n=\$(cat '$CNT_R'); n=\$((n+1)); echo \$n > '$CNT_R'; if [ \$n -eq 2 ] && [ -s '$PID2_FILE' ]; then p2=\$(cat '$PID2_FILE'); kill -9 \$p2 2>/dev/null || true; sleep 0.05; '$FAKE_DAEMON' survivor '$LOG_R' </dev/null >/dev/null 2>&1 & fi; echo 'DEVICE=READY PLUGINS=18'; exit 0"
expect_fail "restart-detects-daemon-replaced-during-probe" env SKYMIC_TEST_DAEMON_EXEC="$FAKE_DAEMON" \
    SKYMIC_TEST_PROBE_CMD="$PROBE_KILL_REP" \
    "$TEST_BIN" restart-coreaudiod expect-present 12
kill -9 "$SUP_R" 2>/dev/null || true; wait "$SUP_R" 2>/dev/null || true
pkill -9 -f "$FAKE_DAEMON" 2>/dev/null || true
echo "[helper-test] PASS (daemon replacement during verification detected and failed)"

# 6. Downgrade refusal + postinstall installed-version & executable SHA-256 verification.
make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.2" "2" "root:wheel"
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.2" "2" "root:wheel"
APP_EXE="$APPS/SkyMic.app/Contents/MacOS/SkyMic"
DRV_EXE="$HAL/SkyMic.driver/Contents/MacOS/SkyMic"
APP_SHA="$(sha256_of "$APP_EXE")"
DRV_SHA="$(sha256_of "$DRV_EXE")"
expect_fail "downgrade-short-ver-refused" "${RUN_H[@]}" "$TEST_BIN" preflight-install 0.1.1 1
expect_fail "downgrade-build-ver-refused" "${RUN_H[@]}" "$TEST_BIN" preflight-install 0.1.2 1
expect_ok "same-version-repair-allowed" "${RUN_H[@]}" "$TEST_BIN" preflight-install 0.1.2 2
expect_ok "verify-installed-matching" "${RUN_H[@]}" "$TEST_BIN" verify-installed 0.1.2 2 "$APP_SHA" "$DRV_SHA"
expect_fail "verify-installed-requires-hashes" "${RUN_H[@]}" "$TEST_BIN" verify-installed 0.1.2 2

RUN_FLOOD_POST=(sudo env SKYMIC_TEST_ROOT="$ROOT" SKYMIC_TEST_SKIP_DAEMON_KILL=1 SKYMIC_TEST_PROBE_CMD="echo 'DEVICE=FLOODED PLUGINS=4096'; exit 4")
POST_FLD_OUT="$("${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5 2>&1)"
printf '%s\n' "$POST_FLD_OUT" | grep -qxF "macOS audio is overloaded by another system service. Restart your Mac to finish."
echo "[helper-test] PASS (postinstall flooded with unchanged regular executables exits 0 and logs clear restart line)"

# Missing executables fail (both app and driver).
clean_dest "$APP_EXE"
expect_fail "postinstall-flooded-missing-app-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.2" "2" "root:wheel"

clean_dest "$DRV_EXE"
expect_fail "postinstall-flooded-missing-driver-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.2" "2" "root:wheel"

# Truncated executables fail (0-byte driver and partial-byte app).
sudo python3 - "$DRV_EXE" <<'PY'
import pathlib, sys
pathlib.Path(sys.argv[1]).write_bytes(b"")
PY
expect_fail "postinstall-flooded-truncated-empty-driver-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.2" "2" "root:wheel"

sudo python3 - "$APP_EXE" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); p.write_bytes(p.read_bytes()[:5])
PY
expect_fail "postinstall-flooded-truncated-partial-app-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.2" "2" "root:wheel"

# Changed executables fail (both app and driver).
sudo python3 - "$APP_EXE" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); b = bytearray(p.read_bytes()); b[0] ^= 1; p.write_bytes(bytes(b))
PY
expect_fail "postinstall-flooded-changed-app-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$APPS/SkyMic.app" "do.claude.skymic.mac" "0.1.2" "2" "root:wheel"

sudo python3 - "$DRV_EXE" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); b = bytearray(p.read_bytes()); b[-1] ^= 1; p.write_bytes(bytes(b))
PY
expect_fail "postinstall-flooded-changed-driver-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.2" "2" "root:wheel"

# Symlink executable pointing to exact-SHA copy fails (O_NOFOLLOW).
sudo cp "$DRV_EXE" "$SENTINEL_DIR/real-drv-exec"
sudo chown root:wheel "$SENTINEL_DIR/real-drv-exec"
clean_dest "$DRV_EXE"
sudo ln -s "$SENTINEL_DIR/real-drv-exec" "$DRV_EXE"
expect_fail "postinstall-flooded-symlink-driver-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.2" "2" "root:wheel"

# FIFO at Contents/MacOS/SkyMic fails immediately without blocking (O_NONBLOCK + S_ISREG).
clean_dest "$DRV_EXE"
sudo mkfifo "$DRV_EXE"
sudo chown root:wheel "$DRV_EXE"
expect_fail "postinstall-flooded-fifo-driver-exec" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.2" "2" "root:wheel"

# Unchanged restored bundles pass again.
expect_ok "postinstall-flooded-unchanged-restored-passes" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5

make_bundle "$HAL/SkyMic.driver" "do.claude.skymic.driver" "0.1.1" "1" "root:wheel"
expect_fail "postinstall-flooded-bad-version-fails" "${RUN_FLOOD_POST[@]}" "$TEST_BIN" postinstall 0.1.2 2 "$APP_SHA" "$DRV_SHA" 5
expect_fail "verify-installed-mismatch-fails" "${RUN_H[@]}" "$TEST_BIN" verify-installed 0.1.2 2 "$APP_SHA" "$DRV_SHA"
clean_dest "$HAL/SkyMic.driver"
expect_fail "verify-installed-missing-driver-fails" "${RUN_H[@]}" "$TEST_BIN" verify-installed 0.1.2 2 "$APP_SHA" "$DRV_SHA"

# Cleanup runs automatically via EXIT trap.
echo "ALL HELPER FOLDER TESTS PASSED!"
