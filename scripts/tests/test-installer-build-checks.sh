#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Non-destructive verification of installer build gates (signing, license pin, clean tree, notarization)
# without touching /Applications or /Library/Audio/Plug-Ins/HAL.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

BUILD_SCRIPT="$REPO_ROOT/scripts/build-mac-installer.sh"
WORK_DIR="${1:-$REPO_ROOT/build/installer-gate-tests}"
mkdir -p "$WORK_DIR"

expect_fail() {
    local label="$1" pattern="$2"; shift 2
    local log="$WORK_DIR/${label}.log" rc=0
    "$@" >"$log" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "ERROR [$label]: Expected failure, but succeeded!" >&2; cat "$log" >&2; exit 1
    fi
    if ! grep -Eq "$pattern" "$log"; then
        echo "ERROR [$label]: Failed (rc=$rc) but output did not match /$pattern/:" >&2; cat "$log" >&2; exit 1
    fi
    echo "[gate-test] PASS ($label): $(grep -Em 1 "$pattern" "$log")"
}

# 1-5: --release signing, team, prebuilt, arch, minOS, tag gates
expect_fail release_no_team_id "requires EXPECTED_TEAM_ID" \
    env -u EXPECTED_TEAM_ID -u DEVELOPER_ID_APPLICATION -u DEVELOPER_ID_INSTALLER \
        "$BUILD_SCRIPT" --release

expect_fail release_no_app_id "requires DEVELOPER_ID_APPLICATION" \
    env -u DEVELOPER_ID_APPLICATION -u DEVELOPER_ID_INSTALLER -u NOTARY_KEYCHAIN_PROFILE \
        -u APPLE_API_KEY_PATH -u APPLE_API_KEY_ID -u APPLE_API_ISSUER \
        EXPECTED_TEAM_ID="TESTTEAM01" \
        "$BUILD_SCRIPT" --release

expect_fail release_wrong_team "requires DEVELOPER_ID_APPLICATION for team TESTTEAM01" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Wrong (AAAAAAAAAA)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" \
        "$BUILD_SCRIPT" --release

expect_fail release_wrong_installer_team "requires DEVELOPER_ID_INSTALLER for team TESTTEAM01" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Wrong (BBBBBBBBBB)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" \
        "$BUILD_SCRIPT" --release

expect_fail release_forbids_prebuilt "forbids prebuilt apps" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" \
        SKIP_APP_BUILD=1 PREBUILT_APP_PATH="/Applications/Safari.app" \
        "$BUILD_SCRIPT" --release

expect_fail release_no_notary "requires notarization credentials" \
    env -u NOTARY_KEYCHAIN_PROFILE -u APPLE_API_KEY_PATH -u APPLE_API_KEY_ID -u APPLE_API_ISSUER \
        EXPECTED_TEAM_ID="TESTTEAM01" \
        DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        "$BUILD_SCRIPT" --release

expect_fail release_wrong_arch "requires universal arm64 and x86_64" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" TARGET_ARCHS="arm64" \
        "$BUILD_SCRIPT" --release

expect_fail release_wrong_minos "requires MIN_MACOS=14\.0" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" MIN_MACOS="15.0" \
        "$BUILD_SCRIPT" --release

expect_fail release_missing_tag "requires git tag" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" VERSION="99.99.99" \
        "$BUILD_SCRIPT" --release

expect_fail mixed_signing "Refusing mixed signing" \
    env -u DEVELOPER_ID_APPLICATION \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        "$BUILD_SCRIPT"

# Verify mismatched WebRTC license version fails build-mac-installer.sh immediately.
BAD_LIC_DIR="$WORK_DIR/bad-licenses"
python3 - "$REPO_ROOT/Driver/installer/licenses" "$BAD_LIC_DIR" <<'PY'
import pathlib, shutil, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
if dst.exists(): shutil.rmtree(dst)
shutil.copytree(src, dst)
(dst / "WEBRTC_VERSION").write_text("999.0.0\n", encoding="utf-8")
PY
expect_fail webrtc_version_mismatch "webrtc-xcframework pin .* != checked-in licenses version" \
    env LIC_DIR="$BAD_LIC_DIR" "$BUILD_SCRIPT"

python3 - "$REPO_ROOT/Driver/installer/licenses/WEBRTC_VERSION" "$REPO_ROOT/Packages/MicLinkRTC/Package.swift" <<'PY'
import pathlib, re, sys
v = pathlib.Path(sys.argv[1]).read_text().strip()
pkg = pathlib.Path(sys.argv[2]).read_text()
m = re.search(r'webrtc-xcframework\.git",\s*exact:\s*"([^"]+)"', pkg)
assert m and m.group(1) == v, f"Pin mismatch: {m} vs {v}"
print(f"[gate-test] PASS (checked-in WebRTC licenses match Package.swift pin {v})")
PY

# Verify no CLI uninstaller exists and line targets hold (<465 helper, <430 build script).
[ ! -e "$REPO_ROOT/scripts/uninstall-skymic.sh" ]
H_LINES="$(wc -l < "$REPO_ROOT/Driver/installer/skymic-pkg-helper.c" | tr -d ' ')"
B_LINES="$(wc -l < "$REPO_ROOT/scripts/build-mac-installer.sh" | tr -d ' ')"
[ "$H_LINES" -lt 465 ] || { echo "FAIL: skymic-pkg-helper.c has $H_LINES lines (>=465)" >&2; exit 1; }
[ "$B_LINES" -lt 430 ] || { echo "FAIL: build-mac-installer.sh has $B_LINES lines (>=430)" >&2; exit 1; }
echo "[gate-test] PASS (no scripts/uninstall-skymic.sh; lines helper=$H_LINES<465 build=$B_LINES<430)"

# Verify installer postinstall embeds both signed executable SHA-256 hashes and 75s deadline after signing,
# and verify uninstaller-first build order (uninstaller built/notarized -> embedded -> gate -> app signed -> installer).
python3 - "$BUILD_SCRIPT" <<'PY'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
i_sign_drv = src.index("run_logged sign-driver-final")
i_pkg_un = src.index("run_logged pkgbuild-uninstaller")
i_fin_un = src.index('finalize_pkg uninstaller "$STAGE_DIR/uninstaller-distribution.xml" "$UNINSTALLER_PKG"')
i_copy_emb = src.index('cp "$UNINSTALLER_PKG" "$APP_RES/SkyMic-Uninstaller.pkg"')
i_gate_emb = src.index('run_logged verify-embedded-uninstaller verify_embedded_uninstaller "$STAGED_APP" "$UNINSTALLER_PKG"')
i_sign_app = src.index("run_logged sign-mac-app")
i_hash_app = src.index('APP_EXEC_SHA256="$(shasum -a 256 "$STAGED_APP/Contents/MacOS/SkyMic"')
i_hash_drv = src.index('DRV_EXEC_SHA256="$(shasum -a 256 "$BUILT_DRIVER/Contents/MacOS/SkyMic"')
i_post = src.index('postinstall "${VERSION}" "${BUILD_NUMBER}" "${APP_EXEC_SHA256}" "${DRV_EXEC_SHA256}" 75')
i_pkg_app = src.index("run_logged pkgbuild-app")
i_fin_inst = src.index('finalize_pkg installer "$STAGE_DIR/distribution.xml" "$INSTALLER_PKG"')
assert i_sign_drv < i_hash_drv < i_post and i_sign_app < i_hash_app < i_post
assert i_pkg_un < i_fin_un < i_copy_emb < i_gate_emb < i_sign_app < i_pkg_app < i_fin_inst
assert 'run_logged "notarize-$tag" notarize_pkg "$out"' in src
print("[gate-test] PASS (uninstaller built/notarized/embedded/verified before app signing; postinstall hashes signed executables)")
PY

# Embedded uninstaller gate tests: missing, symlink, different SHA-256, and --release team signature checks.
EMB_TEST_DIR="$WORK_DIR/embedded-uninstaller-test"
python3 - "$BUILD_SCRIPT" "$EMB_TEST_DIR" <<'PY'
import pathlib, re, shutil, sys
src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
dst = pathlib.Path(sys.argv[2])
if dst.exists(): shutil.rmtree(dst)
(dst / "bin").mkdir(parents=True)
(dst / "SkyMic.app" / "Contents" / "Resources").mkdir(parents=True)
parts = []
m_fail = re.search(r"^fail\(\) \{[^\n]+\}$", src, re.M)
assert m_fail, "Could not extract fail()"
parts.append(m_fail.group(0))
for fn in ("verify_pkg_signature", "verify_embedded_uninstaller"):
    m = re.search(rf"^{fn}\(\) \{{.*?^\}}", src, re.M | re.S)
    assert m, f"Could not extract {fn}()"
    parts.append(m.group(0))
(dst / "gate.sh").write_text("\n\n".join(parts) + "\n", encoding="utf-8")
PY
cat > "$EMB_TEST_DIR/bin/pkgutil" <<'SH'
#!/usr/bin/env bash
case "${FAKE_PKG_SIG_MODE:-good}" in
    good)
        echo "Package \"SkyMic-Uninstaller.pkg\":"
        echo "   Status: signed by a developer certificate issued by Apple for distribution"
        echo "   1. Developer ID Installer: Test (TESTTEAM01)"
        exit 0 ;;
    wrong_team)
        echo "Package \"SkyMic-Uninstaller.pkg\":"
        echo "   Status: signed by a developer certificate issued by Apple for distribution"
        echo "   1. Developer ID Installer: Other Team (AAAAAAAAAA)"
        exit 0 ;;
    unsigned)
        echo "Package \"SkyMic-Uninstaller.pkg\":"
        echo "   Status: no signature"
        exit 1 ;;
esac
SH
chmod 755 "$EMB_TEST_DIR/bin/pkgutil"

EMB_APP="$EMB_TEST_DIR/SkyMic.app"
EMB_FILE="$EMB_APP/Contents/Resources/SkyMic-Uninstaller.pkg"
STANDALONE_FILE="$EMB_TEST_DIR/SkyMic-Uninstaller-0.4.1.pkg"
printf 'xar-fake-uninstaller-bytes-v041\n' > "$STANDALONE_FILE"

# 1. Missing embedded package -> FAIL
python3 -c 'import pathlib,sys; p=pathlib.Path(sys.argv[1]); p.unlink(missing_ok=True)' "$EMB_FILE"
expect_fail embedded_missing "Missing embedded uninstaller in staged app" \
    env RELEASE_MODE=0 DEVELOPER_ID_INSTALLER="" EXPECTED_TEAM_ID=TESTTEAM01 \
        bash -euo pipefail -c "source '$EMB_TEST_DIR/gate.sh'; verify_embedded_uninstaller '$EMB_APP' '$STANDALONE_FILE'"

# 2. Symlink at embedded package path -> FAIL
ln -s "$STANDALONE_FILE" "$EMB_FILE"
expect_fail embedded_symlink "Missing embedded uninstaller in staged app" \
    env RELEASE_MODE=0 DEVELOPER_ID_INSTALLER="" EXPECTED_TEAM_ID=TESTTEAM01 \
        bash -euo pipefail -c "source '$EMB_TEST_DIR/gate.sh'; verify_embedded_uninstaller '$EMB_APP' '$STANDALONE_FILE'"
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).unlink()' "$EMB_FILE"

# 3. Different embedded package (SHA-256 mismatch) -> FAIL
printf 'xar-TAMPERED-uninstaller-bytes-v041\n' > "$EMB_FILE"
expect_fail embedded_different "Embedded uninstaller SHA-256 .* != standalone" \
    env RELEASE_MODE=0 DEVELOPER_ID_INSTALLER="" EXPECTED_TEAM_ID=TESTTEAM01 \
        bash -euo pipefail -c "source '$EMB_TEST_DIR/gate.sh'; verify_embedded_uninstaller '$EMB_APP' '$STANDALONE_FILE'"

# 4. Exact matching embedded package (ad-hoc mode) -> PASS
cp "$STANDALONE_FILE" "$EMB_FILE"
env RELEASE_MODE=0 DEVELOPER_ID_INSTALLER="" EXPECTED_TEAM_ID=TESTTEAM01 \
    bash -euo pipefail -c "source '$EMB_TEST_DIR/gate.sh'; verify_embedded_uninstaller '$EMB_APP' '$STANDALONE_FILE'"
echo "[gate-test] PASS (embedded_match_adhoc: SHA-256 matched)"

# 5. --release mode with expected team TESTTEAM01 -> PASS
env PATH="$EMB_TEST_DIR/bin:$PATH" FAKE_PKG_SIG_MODE=good RELEASE_MODE=1 EXPECTED_TEAM_ID=TESTTEAM01 \
    bash -euo pipefail -c "source '$EMB_TEST_DIR/gate.sh'; verify_embedded_uninstaller '$EMB_APP' '$STANDALONE_FILE'"
echo "[gate-test] PASS (embedded_release_good_team: team TESTTEAM01 verified)"

# 6. --release mode with wrong team -> FAIL
expect_fail embedded_release_wrong_team "Embedded uninstaller signature check failed for team TESTTEAM01" \
    env PATH="$EMB_TEST_DIR/bin:$PATH" FAKE_PKG_SIG_MODE=wrong_team RELEASE_MODE=1 EXPECTED_TEAM_ID=TESTTEAM01 \
        bash -euo pipefail -c "source '$EMB_TEST_DIR/gate.sh'; verify_embedded_uninstaller '$EMB_APP' '$STANDALONE_FILE'"

# 7. --release mode with unsigned embedded package -> FAIL
expect_fail embedded_release_unsigned "Embedded uninstaller signature check failed for team TESTTEAM01" \
    env PATH="$EMB_TEST_DIR/bin:$PATH" FAKE_PKG_SIG_MODE=unsigned RELEASE_MODE=1 EXPECTED_TEAM_ID=TESTTEAM01 \
        bash -euo pipefail -c "source '$EMB_TEST_DIR/gate.sh'; verify_embedded_uninstaller '$EMB_APP' '$STANDALONE_FILE'"

# Dirty source in --release: tracked edits and untracked files both rejected.
DIRTY_REPO="$WORK_DIR/dirty-release-repo"
python3 - "$REPO_ROOT" "$DIRTY_REPO" <<'PY'
import pathlib, shutil, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
if dst.exists(): shutil.rmtree(dst)
(dst / "scripts").mkdir(parents=True)
(dst / "Driver" / "patches").mkdir(parents=True)
shutil.copy2(src / "scripts" / "build-mac-installer.sh", dst / "scripts" / "build-mac-installer.sh")
shutil.copy2(src / "Driver" / "config.env", dst / "Driver" / "config.env")
PY
git -C "$DIRTY_REPO" init -q
git -C "$DIRTY_REPO" add -A
git -C "$DIRTY_REPO" -c commit.gpgsign=false -c user.name="Test" -c user.email="test@example.com" commit -q -m "init"
git -C "$DIRTY_REPO" tag -f v0.1.0 HEAD
echo "# dirty" >> "$DIRTY_REPO/Driver/config.env"
expect_fail release_dirty_tracked "requires a clean git worktree" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" VERSION="0.1.0" \
        "$DIRTY_REPO/scripts/build-mac-installer.sh" --release
git -C "$DIRTY_REPO" checkout -- Driver/config.env
echo "untracked" > "$DIRTY_REPO/Driver/patches/9999-untracked.patch"
expect_fail release_dirty_untracked "requires a clean git worktree" \
    env EXPECTED_TEAM_ID="TESTTEAM01" DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)" \
        DEVELOPER_ID_INSTALLER="Developer ID Installer: Test (TESTTEAM01)" \
        NOTARY_KEYCHAIN_PROFILE="dummy" VERSION="0.1.0" \
        "$DIRTY_REPO/scripts/build-mac-installer.sh" --release

# --release ignores every BH_* and DRIVER_* override from the environment.
UNSET_LINE="$(grep -m 1 'compgen -v BH_' "$BUILD_SCRIPT")"
[ -n "$UNSET_LINE" ] || { echo "FAIL: missing BH_/DRIVER_ env scrub in build-mac-installer.sh" >&2; exit 1; }
env BH_NUMBER_OF_CHANNELS=1 BH_DRIVER_NAME=bad BH_DEVICE_HAS_INPUT=false BH_SAMPLE_RATES=44100 \
    DRIVER_BUNDLE_ID=com.evil.driver DRIVER_FACTORY_UUID=00000000-0000-0000-0000-000000000000 \
    bash -euo pipefail -c "
        $UNSET_LINE
        source '$REPO_ROOT/Driver/config.env'
        [ \"\$BH_NUMBER_OF_CHANNELS\" = '2' ]
        [ \"\$BH_DRIVER_NAME\" = 'do.claude.skymic' ]
        [ \"\$BH_DEVICE_HAS_INPUT\" = 'true' ]
        [ -z \"\$BH_SAMPLE_RATES\" ]
        [ \"\$DRIVER_BUNDLE_ID\" = 'do.claude.skymic.driver' ]
        [ \"\$DRIVER_FACTORY_UUID\" = '13891548-E3A0-491C-B157-BF6395F302E0' ]
    "
echo "[gate-test] PASS (--release strips BH_* and DRIVER_* overrides to approved config.env values)"

# Fake notarytool test: accepted, invalid, network error.
NOTARY_TEST_DIR="$WORK_DIR/notary-test"
python3 - "$BUILD_SCRIPT" "$NOTARY_TEST_DIR" <<'PY'
import pathlib, re, shutil, sys
src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
dst = pathlib.Path(sys.argv[2])
if dst.exists(): shutil.rmtree(dst)
(dst / "bin").mkdir(parents=True)
(dst / "logs").mkdir(parents=True)
m1 = re.search(r"^run_logged\(\) \{.*?^\}", src, re.M | re.S)
m2 = re.search(r"^notarize_pkg\(\) \{.*?^\}", src, re.M | re.S)
assert m1 and m2, "Could not extract run_logged / notarize_pkg"
(dst / "funcs.sh").write_text(m1.group(0) + "\n\n" + m2.group(0) + "\n", encoding="utf-8")
(dst / "fake.pkg").write_text("pkg\n", encoding="utf-8")
PY
cat > "$NOTARY_TEST_DIR/bin/xcrun" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "xcrun $*" >> "$CALL_LOG"
case "$1" in
    notarytool)
        case "$NOTARY_MODE" in
            accepted) echo "  status: Accepted"; exit 0 ;;
            invalid)  echo "  status: Invalid"; exit 0 ;;
            network)  echo "Error: The Internet connection appears to be offline." >&2; exit 1 ;;
            *) exit 2 ;;
        esac ;;
    stapler) exit 0 ;;
    *) exit 2 ;;
esac
SH
cat > "$NOTARY_TEST_DIR/bin/spctl" <<'SH'
#!/usr/bin/env bash
echo "spctl $*" >> "$CALL_LOG"
exit 0
SH
chmod 755 "$NOTARY_TEST_DIR/bin/xcrun" "$NOTARY_TEST_DIR/bin/spctl"

run_notary_case() {
    local mode="$1" expect_rc="$2"
    local call_log="$NOTARY_TEST_DIR/calls-${mode}.log"; : > "$call_log"
    local rc=0
    env PATH="$NOTARY_TEST_DIR/bin:$PATH" NOTARY_MODE="$mode" CALL_LOG="$call_log" \
        LOG_DIR="$NOTARY_TEST_DIR/logs" HAS_NOTARY_PROFILE=1 NOTARY_KEYCHAIN_PROFILE="test-prof" SIGNING_KEYCHAIN="" \
        bash -euo pipefail -c "source '$NOTARY_TEST_DIR/funcs.sh'; run_logged notarize-$mode notarize_pkg '$NOTARY_TEST_DIR/fake.pkg'" \
        >"$NOTARY_TEST_DIR/out-${mode}.log" 2>&1 || rc=$?
    if [ "$expect_rc" -eq 0 ]; then
        [ "$rc" -eq 0 ] || { echo "FAIL [notary $mode]: expected 0, got $rc" >&2; cat "$NOTARY_TEST_DIR/out-${mode}.log" >&2; exit 1; }
        grep -q "xcrun notarytool submit $NOTARY_TEST_DIR/fake.pkg --wait" "$call_log"
        grep -q "xcrun stapler staple $NOTARY_TEST_DIR/fake.pkg" "$call_log"
        grep -q "xcrun stapler validate $NOTARY_TEST_DIR/fake.pkg" "$call_log"
        grep -q "spctl --assess --type install" "$call_log"
    else
        [ "$rc" -ne 0 ] || { echo "FAIL [notary $mode]: expected failure, got 0" >&2; cat "$NOTARY_TEST_DIR/out-${mode}.log" >&2; exit 1; }
        ! grep -q "stapler\|spctl" "$call_log" || { echo "FAIL [notary $mode]: stapler/spctl ran after $mode!" >&2; cat "$call_log" >&2; exit 1; }
    fi
    echo "[gate-test] PASS (fake notarytool: $mode rc=$rc)"
}
run_notary_case accepted 0
run_notary_case invalid 1
run_notary_case network 1

# Uninstaller postinstall script test: after driver removal,
# restart-coreaudiod expect-absent ALWAYS runs even if app or receipt removal fails, then returns failure.
UN_TEST_DIR="$WORK_DIR/uninstaller-script-test"
python3 - "$BUILD_SCRIPT" "$UN_TEST_DIR" <<'PY'
import pathlib, re, shutil, sys
src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
dst = pathlib.Path(sys.argv[2])
if dst.exists(): shutil.rmtree(dst)
(dst / "bin").mkdir(parents=True)
m = re.search(r"cat >\"\$UN_SCRIPTS/postinstall\" <<'SCRIPT'\n(.*?)\nSCRIPT", src, re.S)
assert m, "Could not extract UN_SCRIPTS/postinstall"
p = dst / "postinstall"
p.write_text(m.group(1) + "\n", encoding="utf-8")
p.chmod(0o755)
PY
cat > "$UN_TEST_DIR/skymic-pkg-helper" <<'SH'
#!/bin/sh
echo "helper $*" >> "$UN_LOG"
case "$1 $2" in
    "remove-bundle app") [ "${FAIL_APP:-0}" = "1" ] && exit 1; exit 0 ;;
    "restart-coreaudiod expect-absent") exit "${RESTART_RC:-0}" ;;
    *) exit 0 ;;
esac
SH
cat > "$UN_TEST_DIR/bin/pkgutil" <<'SH'
#!/bin/sh
echo "pkgutil $*" >> "$UN_LOG"
case "$1" in
    --pkg-info)
        grep -qx "$2" "$UN_FORGOTTEN" 2>/dev/null && exit 1
        exit 0 ;;
    --forget)
        [ "${FAIL_RECEIPT:-0}" = "1" ] && exit 1
        echo "$2" >> "$UN_FORGOTTEN"
        exit 0 ;;
esac
exit 0
SH
chmod 755 "$UN_TEST_DIR/skymic-pkg-helper" "$UN_TEST_DIR/bin/pkgutil"

for case_name in app_fail receipt_fail flooded_ok flooded_fail; do
    UN_LOG="$UN_TEST_DIR/${case_name}.log"; : > "$UN_LOG"
    UN_FORGOTTEN="$UN_TEST_DIR/${case_name}.forgotten"; : > "$UN_FORGOTTEN"
    FAIL_APP=0 FAIL_RECEIPT=0 RESTART_RC=0 EXPECT_ZERO=0
    case "$case_name" in
        app_fail)     FAIL_APP=1 ;;
        receipt_fail) FAIL_RECEIPT=1 ;;
        flooded_ok)   RESTART_RC=4; EXPECT_ZERO=1 ;;
        flooded_fail) FAIL_APP=1; RESTART_RC=4 ;;
    esac
    rc=0
    env PATH="$UN_TEST_DIR/bin:$PATH" UN_LOG="$UN_LOG" UN_FORGOTTEN="$UN_FORGOTTEN" FAIL_APP="$FAIL_APP" FAIL_RECEIPT="$FAIL_RECEIPT" RESTART_RC="$RESTART_RC" \
        "$UN_TEST_DIR/postinstall" >/dev/null 2>&1 || rc=$?
    grep -qx "helper restart-coreaudiod expect-absent 75" "$UN_LOG" || { echo "FAIL [$case_name]: restart-coreaudiod did not run!" >&2; exit 1; }
    if [ "$EXPECT_ZERO" -eq 1 ]; then
        if [ ! -e /Library/Audio/Plug-Ins/HAL/SkyMic.driver ] && [ ! -e /Applications/SkyMic.app ]; then
            [ "$rc" -eq 0 ] || { echo "FAIL [$case_name]: expected rc=0, got $rc" >&2; exit 1; }
        fi
    else
        [ "$rc" -ne 0 ] || { echo "FAIL [$case_name]: expected non-zero, got 0" >&2; exit 1; }
    fi
    echo "[gate-test] PASS (uninstaller postinstall $case_name: restart ran, rc=$rc)"
done

# Compile skymic-pkg-helper universal and assert probe-device returns 0..4 with matching output.
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
HELPER_BIN="$WORK_DIR/skymic-pkg-helper"
xcrun clang -arch arm64 -arch x86_64 -isysroot "$SDK_PATH" -mmacosx-version-min=14.0 \
    -Os -Wall -Wextra -Werror -framework CoreAudio -framework CoreFoundation \
    -o "$HELPER_BIN" "$REPO_ROOT/Driver/installer/skymic-pkg-helper.c"
strip -x "$HELPER_BIN"
lipo -archs "$HELPER_BIN" | grep -q "arm64"
lipo -archs "$HELPER_BIN" | grep -q "x86_64"
set +e; PROBE_OUT="$("$HELPER_BIN" probe-device)"; PROBE_RC=$?; set -e
case "$PROBE_RC" in
    0) printf '%s\n' "$PROBE_OUT" | grep -Eq '^DEVICE=READY PLUGINS=[0-9]+$' ;;
    1) printf '%s\n' "$PROBE_OUT" | grep -Eq '^DEVICE=PRESENT_NOT_READY PLUGINS=[0-9]+$' ;;
    2) printf '%s\n' "$PROBE_OUT" | grep -Eq '^DEVICE=ABSENT PLUGINS=[0-9]+$' ;;
    3) printf '%s\n' "$PROBE_OUT" | grep -Eq '^DEVICE=UNKNOWN PLUGINS=(-1|[0-9]+)$' ;;
    4) printf '%s\n' "$PROBE_OUT" | grep -Eq '^DEVICE=FLOODED PLUGINS=[0-9]+$' ;;
    *) echo "FAIL: Unexpected probe-device exit code $PROBE_RC ($PROBE_OUT)" >&2; exit 1 ;;
esac || { echo "FAIL: probe-device output '$PROBE_OUT' did not match rc=$PROBE_RC" >&2; exit 1; }
echo "[gate-test] PASS (skymic-pkg-helper universal; probe-device verified: $PROBE_OUT rc=$PROBE_RC)"

bash -n "$REPO_ROOT/scripts/build-mac-installer.sh"
bash -n "$REPO_ROOT/Driver/build-driver.sh"
echo "[gate-test] PASS (bash -n clean)"

# Installer shows a page as plain text when anything stands before the document type.
for page in "$REPO_ROOT"/Driver/installer/*.html; do
    [ "$(head -c 15 "$page")" = "<!DOCTYPE html>" ] || { echo "FAIL: $page does not start with <!DOCTYPE html>" >&2; exit 1; }
done
echo "[gate-test] PASS (installer pages start with the document type)"
echo "ALL INSTALLER GATE TESTS PASSED!"
