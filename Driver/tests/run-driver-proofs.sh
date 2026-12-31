#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Proves driver patches 0001-0007 on unpatched BlackHole v0.7.3 vs patched SkyMic driver:
#   - Part A: Native macOS UBSan + Guard Malloc (MALLOC_STRICT_SIZE=1) against macOS CoreAudio.framework
#             (macOS ASan/TSan can crash before main on some macOS/Xcode versions, so Part B runs them in iOS Simulator).
#   - Part B: Real Clang AddressSanitizer (-fsanitize=address) AND ThreadSanitizer (-fsanitize=thread)
#             on the exact same BlackHole.c object code running in an ephemeral iOS Simulator.
#   - Part C: build-driver.sh packaging, strings audit, and broken-patch rejection.
set -euo pipefail

DRIVER_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../config.env
source "$DRIVER_DIR/config.env"

WORK_DIR="${1:-$DRIVER_DIR/build/driver-proofs}"
UPSTREAM_DIR="$DRIVER_DIR/BlackHole"
PATCHES_DIR="$DRIVER_DIR/patches"
HARNESS="$DRIVER_DIR/tests/driver_patch_proof.c"

python3 - "$WORK_DIR" "$UPSTREAM_DIR" <<'PY'
import pathlib, shutil, sys
work = pathlib.Path(sys.argv[1])
upstream = pathlib.Path(sys.argv[2])
if work.exists():
    shutil.rmtree(work)
work.mkdir(parents=True)
shutil.copytree(upstream, work / "unpatched")
shutil.copytree(upstream, work / "patched")
PY

for p in "$PATCHES_DIR"/*.patch; do
    echo "[proof] Applying $(basename "$p")"
    patch -d "$WORK_DIR/patched" -p1 -N -F 0 -r - < "$p" >/dev/null
done

MAC_SDK="$(xcrun --sdk macosx --show-sdk-path)"
SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"

# Stage Apple's AudioServerPlugIn headers so BlackHole.c compiles identically for iOS Simulator ASan/TSan.
SIM_INC="$WORK_DIR/sim-inc"
mkdir -p "$SIM_INC/CoreAudio"
cp "$MAC_SDK/System/Library/Frameworks/CoreAudio.framework/Headers/AudioServerPlugIn.h" "$SIM_INC/CoreAudio/"
cp "$MAC_SDK/System/Library/Frameworks/CoreAudio.framework/Headers/AudioHardwareBase.h" "$SIM_INC/CoreAudio/"

COMMON_DEFINES=(
    "-DDEBUG=0"
    "-DkDriver_Name=\"${BH_DRIVER_NAME}\""
    "-DkHas_Driver_Name_Format=${BH_HAS_DRIVER_NAME_FORMAT}"
    "-DkPlugIn_BundleID=\"${DRIVER_BUNDLE_ID}\""
    "-DkPlugIn_Icon=\"${DRIVER_ICON_FILE}\""
    "-DkDevice_Name=\"${BH_DEVICE_NAME}\""
    "-DkDevice2_Name=\"${BH_DEVICE2_NAME}\""
    "-DkManufacturer_Name=\"${BH_MANUFACTURER_NAME}\""
    "-DkBox_Name=\"${BH_BOX_NAME}\""
    "-DkBox_Model_Name=\"${BH_BOX_MODEL_NAME}\""
    "-DkBox_Manufacturer_Name=\"${BH_BOX_MANUFACTURER_NAME}\""
    "-DkBox_Serial_Number=\"${BH_BOX_SERIAL_NUMBER}\""
    "-DkNumber_Of_Channels=${BH_NUMBER_OF_CHANNELS}"
    "-DkLatency_Frame_Size=${BH_LATENCY_FRAME_SIZE}"
    "-DkDevice_IsHidden=${BH_DEVICE_IS_HIDDEN}"
    "-DkDevice_HasInput=${BH_DEVICE_HAS_INPUT}"
    "-DkDevice_HasOutput=${BH_DEVICE_HAS_OUTPUT}"
    "-DkDevice2_IsHidden=${BH_DEVICE2_IS_HIDDEN}"
    "-DkDevice2_HasInput=${BH_DEVICE2_HAS_INPUT}"
    "-DkDevice2_HasOutput=${BH_DEVICE2_HAS_OUTPUT}"
    "-DEXPECTED_BOX_UID=\"${BH_DRIVER_NAME}_UID\""
    "-DEXPECTED_DEVICE_UID=\"${BH_DRIVER_NAME}_UID\""
    "-DEXPECTED_DEVICE2_UID=\"${BH_DRIVER_NAME}_2_UID\""
    "-DEXPECTED_BOX_NAME=\"${BH_BOX_NAME}\""
    "-DEXPECTED_BOX_MODEL=\"${BH_BOX_MODEL_NAME}\""
    "-DEXPECTED_BOX_MANUFACTURER=\"${BH_BOX_MANUFACTURER_NAME}\""
    "-DEXPECTED_BOX_SERIAL=\"${BH_BOX_SERIAL_NUMBER}\""
)

build_macos_ubsan() {
    local variant="$1"
    local src="$WORK_DIR/$variant/BlackHole/BlackHole.c"
    xcrun clang -c -isysroot "$MAC_SDK" -fsanitize=undefined -fno-sanitize-recover=all -fno-omit-frame-pointer -O1 -g \
        -Wno-format-extra-args "${COMMON_DEFINES[@]}" "$src" -o "$WORK_DIR/mac_${variant}.o"
    xcrun clang -isysroot "$MAC_SDK" -fsanitize=undefined -fno-sanitize-recover=all -fno-omit-frame-pointer -O1 -g \
        "${COMMON_DEFINES[@]}" "$HARNESS" "$WORK_DIR/mac_${variant}.o" \
        -framework Accelerate -framework CoreAudio -framework CoreFoundation \
        -o "$WORK_DIR/mac_${variant}"

    xcrun clang -c -isysroot "$MAC_SDK" -fsanitize=undefined -fno-sanitize-recover=all -fno-omit-frame-pointer -O1 -g \
        -Wno-format-extra-args "${COMMON_DEFINES[@]}" -Dcalloc=bh_test_calloc "$src" -o "$WORK_DIR/mac_${variant}_f16.o"
    xcrun clang -isysroot "$MAC_SDK" -fsanitize=undefined -fno-sanitize-recover=all -fno-omit-frame-pointer -O1 -g \
        "${COMMON_DEFINES[@]}" -DBH_TEST_INTERPOSE_CALLOC "$HARNESS" "$WORK_DIR/mac_${variant}_f16.o" \
        -framework Accelerate -framework CoreAudio -framework CoreFoundation \
        -o "$WORK_DIR/mac_${variant}_f16"
}

build_sim_san() {
    local san="$1" # address or thread
    local variant="$2"
    local src="$WORK_DIR/$variant/BlackHole/BlackHole.c"
    xcrun clang -c -isysroot "$SIM_SDK" -target arm64-apple-ios17.0-simulator -I"$SIM_INC" \
        -fsanitize="$san" -fno-omit-frame-pointer -O1 -g \
        -Wno-format-extra-args "${COMMON_DEFINES[@]}" "$src" -o "$WORK_DIR/sim_${san}_${variant}.o"
    xcrun clang -isysroot "$SIM_SDK" -target arm64-apple-ios17.0-simulator -I"$SIM_INC" \
        -fsanitize="$san" -fno-omit-frame-pointer -O1 -g \
        "${COMMON_DEFINES[@]}" "$HARNESS" "$WORK_DIR/sim_${san}_${variant}.o" \
        -framework Accelerate -framework CoreFoundation \
        -o "$WORK_DIR/sim_${san}_${variant}"

    if [ "$san" = "address" ]; then
        xcrun clang -c -isysroot "$SIM_SDK" -target arm64-apple-ios17.0-simulator -I"$SIM_INC" \
            -fsanitize=address -fno-omit-frame-pointer -O1 -g \
            -Wno-format-extra-args "${COMMON_DEFINES[@]}" -Dcalloc=bh_test_calloc "$src" -o "$WORK_DIR/sim_address_${variant}_f16.o"
        xcrun clang -isysroot "$SIM_SDK" -target arm64-apple-ios17.0-simulator -I"$SIM_INC" \
            -fsanitize=address -fno-omit-frame-pointer -O1 -g \
            "${COMMON_DEFINES[@]}" -DBH_TEST_INTERPOSE_CALLOC "$HARNESS" "$WORK_DIR/sim_address_${variant}_f16.o" \
            -framework Accelerate -framework CoreFoundation \
            -o "$WORK_DIR/sim_address_${variant}_f16"
    fi
}

echo "[proof] Compiling macOS UBSan + iOS Simulator ASan + iOS Simulator TSan binaries..."
build_macos_ubsan unpatched
build_macos_ubsan patched
build_sim_san address unpatched
build_sim_san address patched
build_sim_san thread unpatched
build_sim_san thread patched

run_expect_fail() {
    local label="$1"; shift
    local log="$WORK_DIR/${label}.log"
    set +e
    perl -e 'alarm 60; exec @ARGV' "$@" >"$log" 2>&1
    local rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        echo "ERROR: Expected failure for $label, but exited 0!" >&2
        cat "$log" >&2
        exit 1
    fi
    echo "[proof] CONFIRMED FAULT ($label, exit=$rc):"
    grep -E 'ERROR: AddressSanitizer:|SUMMARY: AddressSanitizer:|WARNING: ThreadSanitizer:|SUMMARY: ThreadSanitizer:|runtime error:|FAIL \[|Segmentation fault|Bus error' "$log" | head -n 6 || tail -n 6 "$log"
}

run_expect_pass() {
    local label="$1"; shift
    local log="$WORK_DIR/${label}.log"
    if ! perl -e 'alarm 60; exec @ARGV' "$@" >"$log" 2>&1; then
        echo "ERROR: Expected PASS for $label, but failed!" >&2
        cat "$log" >&2
        exit 1
    fi
    echo "[proof] VERIFIED PASS ($label):"
    grep -E 'PASS:|\[F[0-9]' "$log" | tail -n 6
}

echo "=== Part A: Native macOS UBSan + Guard Malloc ==="
GMALLOC=(env DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib)
run_expect_fail mac_unpatched_f1           "$WORK_DIR/mac_unpatched" f1
run_expect_fail mac_unpatched_f2_translate "$WORK_DIR/mac_unpatched" f2-translate
run_expect_fail mac_unpatched_f2_resbundle "$WORK_DIR/mac_unpatched" f2-resbundle
run_expect_fail mac_unpatched_f3           "${GMALLOC[@]}" "$WORK_DIR/mac_unpatched" f3
run_expect_fail mac_unpatched_f10          "$WORK_DIR/mac_unpatched" f10
run_expect_fail mac_unpatched_f16          "$WORK_DIR/mac_unpatched_f16" f16

run_expect_pass mac_patched_f1             "$WORK_DIR/mac_patched" f1
run_expect_pass mac_patched_f2_translate   "$WORK_DIR/mac_patched" f2-translate
run_expect_pass mac_patched_f2_resbundle   "$WORK_DIR/mac_patched" f2-resbundle
run_expect_pass mac_patched_f3             "${GMALLOC[@]}" "$WORK_DIR/mac_patched" f3
run_expect_pass mac_patched_f4             "$WORK_DIR/mac_patched" f4 1500
run_expect_pass mac_patched_f4_nonblock    "$WORK_DIR/mac_patched_f16" f4-nonblock
run_expect_pass mac_patched_f10            "$WORK_DIR/mac_patched" f10
run_expect_pass mac_patched_f16            "$WORK_DIR/mac_patched_f16" f16
run_expect_pass mac_patched_m7             "$WORK_DIR/mac_patched" m7
run_expect_pass mac_patched_loopback       "$WORK_DIR/mac_patched" loopback

echo "=== Part B: iOS Simulator Real AddressSanitizer & ThreadSanitizer ==="
SIM_SPEC="$(python3 - <<'PY'
import json, subprocess, sys
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "-j", "runtimes", "devicetypes"], text=True))
runtimes = [r for r in data.get("runtimes", []) if r.get("isAvailable") and r.get("identifier", "").startswith("com.apple.CoreSimulator.SimRuntime.iOS-")]
if not runtimes:
    sys.exit("ERROR: No available iOS Simulator runtime found")
runtimes.sort(key=lambda r: [int(x) for x in r.get("version", "0").split(".") if x.isdigit()], reverse=True)
rt = runtimes[0]
supported = {d.get("identifier") for d in rt.get("supportedDeviceTypes", [])}
devtypes = data.get("devicetypes", [])
preferred = [
    d["identifier"] for d in devtypes
    if d.get("identifier") in supported and ("iPad" in d.get("name", "") or "iPhone" in d.get("name", ""))
]
if not preferred:
    preferred = [d["identifier"] for d in devtypes if d.get("identifier") in supported]
if not preferred:
    sys.exit("ERROR: No supported iOS Simulator device type found")
print(preferred[0])
print(rt["identifier"])
PY
)"
SIM_DEVTYPE="$(printf '%s\n' "$SIM_SPEC" | sed -n '1p')"
SIM_RUNTIME="$(printf '%s\n' "$SIM_SPEC" | sed -n '2p')"
SIM_UDID="$(xcrun simctl create SkyMic-Driver-Proofs "$SIM_DEVTYPE" "$SIM_RUNTIME")"
cleanup_sim() {
    if [ -n "${SIM_UDID:-}" ]; then
        xcrun simctl shutdown "$SIM_UDID" 2>/dev/null || true
        xcrun simctl delete "$SIM_UDID" 2>/dev/null || true
    fi
}
trap cleanup_sim EXIT

xcrun simctl boot "$SIM_UDID"
# Wait until launchd_sim runs a program of ours (no need for full LaunchServices Data Migration).
# A first boot takes a few seconds on a developer Mac and up to several minutes on a hosted CI machine.
# The probe is built here because a simulator runtime does not have to contain /usr/bin/true.
printf 'int main(void) { return 0; }\n' > "$WORK_DIR/sim_probe.c"
xcrun clang -isysroot "$SIM_SDK" -target arm64-apple-ios17.0-simulator "$WORK_DIR/sim_probe.c" -o "$WORK_DIR/sim_probe"
SIM_READY=0
SIM_DEADLINE=$((SECONDS + 420))
while [ "$SECONDS" -lt "$SIM_DEADLINE" ]; do
    if perl -e 'alarm 45; exec @ARGV' xcrun simctl spawn "$SIM_UDID" "$WORK_DIR/sim_probe" >"$WORK_DIR/sim_probe.log" 2>&1; then
        SIM_READY=1
        break
    fi
    sleep 2
done
if [ "$SIM_READY" -ne 1 ]; then
    echo "ERROR: Ephemeral iOS Simulator did not become ready for simctl spawn. Last output:" >&2
    cat "$WORK_DIR/sim_probe.log" >&2
    xcrun simctl list devices | grep "$SIM_UDID" >&2 || true
    exit 1
fi

SIM_ASAN=(env SIMCTL_CHILD_ASAN_OPTIONS="symbolize=0:detect_leaks=0:abort_on_error=0" xcrun simctl spawn "$SIM_UDID")
SIM_TSAN=(env SIMCTL_CHILD_TSAN_OPTIONS="symbolize=0:halt_on_error=1" xcrun simctl spawn "$SIM_UDID")

run_expect_fail sim_asan_unpatched_f1           "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_unpatched" f1
run_expect_fail sim_asan_unpatched_f2_translate "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_unpatched" f2-translate
run_expect_fail sim_asan_unpatched_f2_resbundle "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_unpatched" f2-resbundle
run_expect_fail sim_asan_unpatched_f3           "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_unpatched" f3
run_expect_fail sim_asan_unpatched_f16          "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_unpatched_f16" f16
run_expect_fail sim_tsan_unpatched_f4           "${SIM_TSAN[@]}" "$WORK_DIR/sim_thread_unpatched" f4 1000
run_expect_fail sim_tsan_unpatched_m7           "${SIM_TSAN[@]}" "$WORK_DIR/sim_thread_unpatched" m7

run_expect_pass sim_asan_patched_f1             "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_patched" f1
run_expect_pass sim_asan_patched_f2_translate   "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_patched" f2-translate
run_expect_pass sim_asan_patched_f2_resbundle   "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_patched" f2-resbundle
run_expect_pass sim_asan_patched_f3             "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_patched" f3
run_expect_pass sim_asan_patched_f10            "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_patched" f10
run_expect_pass sim_asan_patched_f16            "${SIM_ASAN[@]}" "$WORK_DIR/sim_address_patched_f16" f16
run_expect_pass sim_tsan_patched_f4             "${SIM_TSAN[@]}" "$WORK_DIR/sim_thread_patched" f4 1500
run_expect_pass sim_tsan_patched_m7             "${SIM_TSAN[@]}" "$WORK_DIR/sim_thread_patched" m7

cleanup_sim
SIM_UDID=""

echo "=== Part C: build-driver.sh packaging, strings audit, and broken-patch rejection ==="
"$DRIVER_DIR/build-driver.sh" "$WORK_DIR/built-driver" > "$WORK_DIR/build-driver.log" 2>&1
tail -n 12 "$WORK_DIR/build-driver.log"

echo "[proof] strings - SkyMic.driver/Contents/MacOS/SkyMic | grep -iE blackhole|existential|dd658747:"
strings - "$WORK_DIR/built-driver/SkyMic.driver/Contents/MacOS/SkyMic" | grep -iE 'blackhole|existential|dd658747' || echo "(no matches)"

python3 - "$DRIVER_DIR" "$WORK_DIR/broken-driver-test" <<'PY'
import pathlib, shutil, sys
src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
if dst.exists():
    shutil.rmtree(dst)
shutil.copytree(src, dst, ignore=shutil.ignore_patterns("build"))
(dst / "patches" / "9999-broken-test.patch").write_text(
    "Subject: intentional bad patch\n\n--- a/BlackHole/BlackHole.c\n+++ b/BlackHole/BlackHole.c\n@@ -1,3 +1,3 @@\n-THIS LINE DOES NOT EXIST IN BLACKHOLE\n+REPLACEMENT\n",
    encoding="utf-8",
)
PY
set +e
"$WORK_DIR/broken-driver-test/build-driver.sh" "$WORK_DIR/broken-out" > "$WORK_DIR/broken-patch.log" 2>&1
BROKEN_RC=$?
set -e
if [ "$BROKEN_RC" -eq 0 ]; then
    echo "ERROR: build-driver.sh succeeded despite broken patch!" >&2
    exit 1
fi
echo "[proof] VERIFIED PASS (broken patch rejected by build-driver.sh, exit=$BROKEN_RC)"
tail -n 5 "$WORK_DIR/broken-patch.log"

echo "ALL DRIVER PROOFS (macOS UBSan+GuardMalloc + iOS Sim ASan + iOS Sim TSan + build-driver.sh) PASSED!"
