#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Builds SkyMic-Uninstaller-<v>.pkg first, embeds it into SkyMic.app before app signing,
# then builds SkyMic-<v>.pkg (SkyMic.app + SkyMic.driver). Pass --release for strict signing/notarization.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

RELEASE_MODE="${RELEASE_MODE:-0}"
for arg in "$@"; do
    case "$arg" in
        --release) RELEASE_MODE=1 ;;
        -h|--help) echo "Usage: scripts/build-mac-installer.sh [--release]"; exit 0 ;;
        *) echo "ERROR: Unknown option: $arg" >&2; exit 2 ;;
    esac
done

VERSION="${VERSION:-0.4.1}"; BUILD_NUMBER="${BUILD_NUMBER:-1}"
APP_CONFIGURATION="${APP_CONFIGURATION:-Release}"; TARGET_ARCHS="${TARGET_ARCHS:-arm64 x86_64}"
MIN_MACOS="${MIN_MACOS:-14.0}"; EXPECTED_TEAM_ID="${EXPECTED_TEAM_ID:-}"
SOURCE_REPO_URL="${SOURCE_REPO_URL:-https://github.com/claudes-world/skymic}"
RELEASE_TAG="${RELEASE_TAG:-v${VERSION}}"
CORRESPONDING_SOURCE_URL="${CORRESPONDING_SOURCE_URL:-${SOURCE_REPO_URL}/tree/${RELEASE_TAG}}"

OUT_DIR="${OUT_DIR:-$REPO_ROOT/build/mac-installer}"; STAGE_DIR="$OUT_DIR/stage"
DERIVED_DATA="${DERIVED_DATA:-$OUT_DIR/DerivedData}"; LOG_DIR="${LOG_DIR:-$OUT_DIR/logs}"

DEVELOPER_ID_APPLICATION="${DEVELOPER_ID_APPLICATION:-}"; DEVELOPER_ID_INSTALLER="${DEVELOPER_ID_INSTALLER:-}"
SIGNING_KEYCHAIN="${SIGNING_KEYCHAIN:-}"; NOTARY_KEYCHAIN_PROFILE="${NOTARY_KEYCHAIN_PROFILE:-}"
APPLE_API_KEY_PATH="${APPLE_API_KEY_PATH:-}"; APPLE_API_KEY_ID="${APPLE_API_KEY_ID:-}"; APPLE_API_ISSUER="${APPLE_API_ISSUER:-}"
SKIP_APP_BUILD="${SKIP_APP_BUILD:-0}"; PREBUILT_APP_PATH="${PREBUILT_APP_PATH:-}"

fail() { echo "ERROR: $*" >&2; exit 1; }
clean_dir() { python3 -c 'import pathlib,shutil,sys; p=pathlib.Path(sys.argv[1]); shutil.rmtree(p, ignore_errors=True)' "$1"; }

# 0. Preflight gates (signing, notarization, release provenance, WebRTC license pin)
if [ -n "$DEVELOPER_ID_INSTALLER" ] && [ -z "$DEVELOPER_ID_APPLICATION" ]; then
    fail "Refusing mixed signing: DEVELOPER_ID_INSTALLER is set without DEVELOPER_ID_APPLICATION."
fi
HAS_NOTARY_PROFILE=0; [ -n "$NOTARY_KEYCHAIN_PROFILE" ] && HAS_NOTARY_PROFILE=1
HAS_NOTARY_API_KEY=0
if [ -n "$APPLE_API_KEY_PATH" ] || [ -n "$APPLE_API_KEY_ID" ] || [ -n "$APPLE_API_ISSUER" ]; then
    [ -n "$APPLE_API_KEY_PATH" ] && [ -n "$APPLE_API_KEY_ID" ] && [ -n "$APPLE_API_ISSUER" ] || fail "Partial App Store Connect API credentials."
    [ -r "$APPLE_API_KEY_PATH" ] || fail "Unreadable APPLE_API_KEY_PATH: $APPLE_API_KEY_PATH"
    HAS_NOTARY_API_KEY=1
fi

if [ "$RELEASE_MODE" = "1" ]; then
    echo "[installer] Strict --release mode enabled (expected team $EXPECTED_TEAM_ID)."
    [ -z "${LIC_DIR:-}" ] || fail "--release forbids overriding LIC_DIR."
    [[ "$EXPECTED_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || fail "--release requires EXPECTED_TEAM_ID (10-character Apple Team ID)."
    [ "$SKIP_APP_BUILD" != "1" ] && [ -z "$PREBUILT_APP_PATH" ] || \
        fail "--release forbids prebuilt apps (SKIP_APP_BUILD / PREBUILT_APP_PATH); release mode always builds itself."
    case "$DEVELOPER_ID_APPLICATION" in "Developer ID Application:"*"(${EXPECTED_TEAM_ID})") ;; *)
        fail "--release requires DEVELOPER_ID_APPLICATION for team $EXPECTED_TEAM_ID." ;; esac
    case "$DEVELOPER_ID_INSTALLER" in "Developer ID Installer:"*"(${EXPECTED_TEAM_ID})") ;; *)
        fail "--release requires DEVELOPER_ID_INSTALLER for team $EXPECTED_TEAM_ID." ;; esac
    [ $((HAS_NOTARY_PROFILE + HAS_NOTARY_API_KEY)) -gt 0 ] || fail "--release requires notarization credentials."
    [ "$APP_CONFIGURATION" = "Release" ] || fail "--release requires APP_CONFIGURATION=Release."
    [ "$MIN_MACOS" = "14.0" ] || fail "--release requires MIN_MACOS=14.0."
    HAS_ARM=0; HAS_X64=0
    for a in $TARGET_ARCHS; do
        case "$a" in arm64) HAS_ARM=1 ;; x86_64) HAS_X64=1 ;; *) fail "--release refuses arch '$a'." ;; esac
    done
    [ "$HAS_ARM" -eq 1 ] && [ "$HAS_X64" -eq 1 ] || fail "--release requires universal arm64 and x86_64."
    [ -z "$SIGNING_KEYCHAIN" ] || [ -f "$SIGNING_KEYCHAIN" ] || fail "SIGNING_KEYCHAIN missing: $SIGNING_KEYCHAIN"
    TAG_COMMIT="$(git rev-parse --verify "refs/tags/${RELEASE_TAG}^{commit}" 2>/dev/null || true)"
    HEAD_COMMIT="$(git rev-parse HEAD 2>/dev/null || true)"
    [ -n "$HEAD_COMMIT" ] && [ -n "$TAG_COMMIT" ] && [ "$TAG_COMMIT" = "$HEAD_COMMIT" ] || \
        fail "--release requires git tag '${RELEASE_TAG}' to exist and point to HEAD (${HEAD_COMMIT:-none})."
    [ -z "$(git status --porcelain --untracked-files=all 2>/dev/null)" ] || \
        fail "--release requires a clean git worktree (no tracked edits or untracked files)."
    while IFS= read -r v; do [ -n "$v" ] && unset "$v"; done < <(compgen -v BH_ || true; compgen -v DRIVER_ || true)
fi

LIC_DIR="${LIC_DIR:-$REPO_ROOT/Driver/installer/licenses}"
WEBRTC_LIC_VER="$(tr -d ' \t\r\n' < "$LIC_DIR/WEBRTC_VERSION")"
for req in LICENSE-WebRTC.txt LICENSE-LiveKitWebRTC.txt LICENSE-WebRTC-Parts.txt LICENSE-Apache-2.0.txt LICENSE-LLVM-Exception.txt; do
    [ -s "$LIC_DIR/$req" ] || fail "Missing checked-in license file: $LIC_DIR/$req"
done
python3 - "$REPO_ROOT/Packages/MicLinkRTC/Package.swift" "$WEBRTC_LIC_VER" <<'PY'
import pathlib, re, sys
m = re.search(r'webrtc-xcframework\.git",\s*exact:\s*"([^"]+)"', pathlib.Path(sys.argv[1]).read_text())
if not m or m.group(1) != sys.argv[2]:
    raise SystemExit(f"ERROR: Package.swift webrtc-xcframework pin ({m.group(1) if m else 'missing'}) != checked-in licenses version ({sys.argv[2]})")
PY

mkdir -p "$OUT_DIR" "$LOG_DIR"
clean_dir "$STAGE_DIR"; mkdir -p "$STAGE_DIR"

run_logged() {
    local name="$1"; shift; local log="$LOG_DIR/$name.log" rc=0
    echo "[installer] $name..."
    "$@" >"$log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: step '$name' failed (exit $rc). Tail of $log:" >&2
        tail -n 30 "$log" >&2 || true; exit "$rc"
    fi
}

codesign_one() {
    local target="$1"; shift; local args=(--force)
    if [ -n "$DEVELOPER_ID_APPLICATION" ]; then args+=(--options runtime --timestamp --sign "$DEVELOPER_ID_APPLICATION")
    else args+=(--sign -); fi
    if [ -n "$SIGNING_KEYCHAIN" ]; then args+=(--keychain "$SIGNING_KEYCHAIN"); fi
    codesign "${args[@]}" "$@" "$target" && codesign --verify --strict --verbose=2 "$target"
}

render_vars() {
    python3 - "$VERSION" "$BUILD_NUMBER" "$RELEASE_TAG" "$CORRESPONDING_SOURCE_URL" \
              "$(echo "$TARGET_ARCHS" | tr ' ' ',')" "$MIN_MACOS" "$@" <<'PY'
import pathlib, re, sys
ver, bld, tag, url, archs, mm, *files = sys.argv[1:]
rep = {"{{VERSION}}": ver, "{{BUILD_NUMBER}}": bld, "{{RELEASE_TAG}}": tag,
       "{{CORRESPONDING_SOURCE_URL}}": url, "{{HOST_ARCHS_CSV}}": archs, "{{MIN_MACOS}}": mm}
for f in files:
    p = pathlib.Path(f); t = p.read_text(encoding="utf-8")
    for k, v in rep.items(): t = t.replace(k, v)
    if re.search(r"\{\{[A-Z0-9_]+\}\}", t): raise SystemExit(f"ERROR: Unexpanded placeholder in {f}")
    p.write_text(t, encoding="utf-8")
PY
}

verify_pkg_signature() {
    local out; out="$(pkgutil --check-signature "$1" 2>&1)" || return 1
    grep -q "Status: signed by a developer certificate issued by Apple for distribution" <<<"$out" &&
        grep -Eq "Developer ID Installer:.*\(${EXPECTED_TEAM_ID}\)" <<<"$out"
}
verify_embedded_uninstaller() {
    local emb="$1/Contents/Resources/SkyMic-Uninstaller.pkg" standalone="$2" h_emb h_out
    [ -f "$emb" ] && [ ! -L "$emb" ] && [ -s "$emb" ] || fail "Missing embedded uninstaller in staged app: $emb"
    [ -f "$standalone" ] && [ -s "$standalone" ] || fail "Missing standalone uninstaller package: $standalone"
    h_emb="$(shasum -a 256 "$emb" | awk '{print $1}')"
    h_out="$(shasum -a 256 "$standalone" | awk '{print $1}')"
    [[ "$h_emb" =~ ^[0-9a-f]{64}$ ]] && [ "$h_emb" = "$h_out" ] || fail "Embedded uninstaller SHA-256 ($h_emb) != standalone ($h_out)."
    if [ "${RELEASE_MODE:-0}" = "1" ] || [ -n "${DEVELOPER_ID_INSTALLER:-}" ]; then
        verify_pkg_signature "$emb" || fail "Embedded uninstaller signature check failed for team ${EXPECTED_TEAM_ID}."
    fi
}

notarize_pkg() {
    local pkg="$1" out="" rc=0
    local args=(notarytool submit "$pkg" --wait)
    if [ "$HAS_NOTARY_PROFILE" -eq 1 ]; then
        args+=(--keychain-profile "$NOTARY_KEYCHAIN_PROFILE")
        if [ -n "$SIGNING_KEYCHAIN" ]; then args+=(--keychain "$SIGNING_KEYCHAIN"); fi
    else
        args+=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
    fi
    out="$(xcrun "${args[@]}" 2>&1)" || rc=$?
    printf '%s\n' "$out"
    [ "$rc" -eq 0 ] || return "$rc"
    grep -q "status: Accepted" <<<"$out" || return 1
    xcrun stapler staple "$pkg" || return 1
    xcrun stapler validate "$pkg" || return 1
    spctl --assess --type install --verbose=4 "$pkg" || return 1
}

finalize_pkg() {
    local tag="$1" dist="$2" out="$3"
    run_logged "productbuild-$tag" productbuild ${PB_SIGN[@]+"${PB_SIGN[@]}"} \
        --distribution "$dist" --resources "$RES" --package-path "$COMP" "$out"
    [ -z "$DEVELOPER_ID_INSTALLER" ] || run_logged "verify-$tag-signature" verify_pkg_signature "$out"
    if [ "$RELEASE_MODE" = "1" ] || { [ -n "$DEVELOPER_ID_INSTALLER" ] && [ $((HAS_NOTARY_PROFILE + HAS_NOTARY_API_KEY)) -gt 0 ]; }; then
        run_logged "notarize-$tag" notarize_pkg "$out"
    fi
}

PB_SIGN=()
if [ -n "$DEVELOPER_ID_INSTALLER" ]; then
    PB_SIGN=(--sign "$DEVELOPER_ID_INSTALLER" --timestamp)
    [ -n "$SIGNING_KEYCHAIN" ] && PB_SIGN+=(--keychain "$SIGNING_KEYCHAIN")
fi

# 1. Build & sign privileged helper (packaged ONLY inside .pkg scripts)
BUILT_HELPER="$STAGE_DIR/skymic-pkg-helper"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
ARCH_FLAGS=(); for a in $TARGET_ARCHS; do ARCH_FLAGS+=(-arch "$a"); done
run_logged build-pkg-helper xcrun clang "${ARCH_FLAGS[@]}" -isysroot "$SDK_PATH" \
    -mmacosx-version-min="$MIN_MACOS" -Os -Wall -Wextra -Werror \
    -framework CoreAudio -framework CoreFoundation \
    -o "$BUILT_HELPER" "$REPO_ROOT/Driver/installer/skymic-pkg-helper.c"
strip -x "$BUILT_HELPER"; chmod 755 "$BUILT_HELPER"
run_logged sign-pkg-helper codesign_one "$BUILT_HELPER"

# 2. Build SkyMic.driver from verbatim Driver/BlackHole/ + Driver/patches/
DRIVER_STAGE_ROOT="$STAGE_DIR/driver-root"; mkdir -p "$DRIVER_STAGE_ROOT"
DRIVER_SHORT_VERSION="$VERSION" DRIVER_BUILD_VERSION="$BUILD_NUMBER" \
DRIVER_ARCHS="$TARGET_ARCHS" DRIVER_MIN_MACOS="$MIN_MACOS" \
CORRESPONDING_SOURCE_URL="$CORRESPONDING_SOURCE_URL" \
DEVELOPER_ID_APPLICATION="$DEVELOPER_ID_APPLICATION" SIGNING_KEYCHAIN="$SIGNING_KEYCHAIN" \
    run_logged build-driver "$REPO_ROOT/Driver/build-driver.sh" "$DRIVER_STAGE_ROOT"
BUILT_DRIVER="$DRIVER_STAGE_ROOT/SkyMic.driver"
[ -d "$BUILT_DRIVER" ] || fail "Expected built driver at $BUILT_DRIVER"
clean_dir "$DRIVER_STAGE_ROOT/patched-source"

# 3. Build SkyMic.app and verify resolved WebRTC version matches checked-in licenses
APP_STAGE_ROOT="$STAGE_DIR/app-root"; mkdir -p "$APP_STAGE_ROOT"
STAGED_APP="$APP_STAGE_ROOT/SkyMic.app"
if [ "$SKIP_APP_BUILD" = "1" ] && [ -n "$PREBUILT_APP_PATH" ]; then
    [ -d "$PREBUILT_APP_PATH" ] || fail "PREBUILT_APP_PATH not found: $PREBUILT_APP_PATH"
    ditto "$PREBUILT_APP_PATH" "$STAGED_APP"
else
    run_logged xcodegen xcodegen generate --spec "$REPO_ROOT/project.yml"
    XCODE_PROJ="$REPO_ROOT/$(sed -n 's/^name: *//p' "$REPO_ROOT/project.yml").xcodeproj"
    MAC_SCHEME="MicLinkMac"
    if grep -Eq '^[[:space:]]+SkyMicMac:[[:space:]]*$' "$REPO_ROOT/project.yml"; then MAC_SCHEME="SkyMicMac"; fi
    run_logged build-mac-app xcodebuild build \
        -project "$XCODE_PROJ" -scheme "$MAC_SCHEME" -configuration "$APP_CONFIGURATION" \
        -destination "platform=macOS" -derivedDataPath "$DERIVED_DATA" -jobs 4 \
        PRODUCT_NAME=SkyMic PRODUCT_BUNDLE_IDENTIFIER=do.claude.skymic.mac \
        MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
        MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS" ARCHS="$TARGET_ARCHS" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO

    python3 - "$XCODE_PROJ/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" \
              "$DERIVED_DATA/SourcePackages/workspace-state.json" "$WEBRTC_LIC_VER" <<'PY'
import json, pathlib, sys
pr, ws, exp = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
res = None
if pr.is_file():
    d = json.loads(pr.read_text())
    for p in d.get("pins", d.get("object", {}).get("pins", [])):
        if p.get("identity") == "webrtc-xcframework" or "webrtc-xcframework" in p.get("location", ""):
            res = p.get("state", {}).get("version")
if not res and ws.is_file():
    for dep in json.loads(ws.read_text()).get("object", {}).get("dependencies", []):
        if dep.get("packageRef", {}).get("identity") == "webrtc-xcframework":
            res = dep.get("state", {}).get("checkoutState", {}).get("version")
if res != exp:
    raise SystemExit(f"ERROR: Resolved webrtc-xcframework ({res!r}) != checked-in licenses ({exp!r})")
print(f"Verified resolved webrtc-xcframework version: {res}")
PY
    BUILT_APP="$DERIVED_DATA/Build/Products/$APP_CONFIGURATION/SkyMic.app"
    [ -d "$BUILT_APP" ] || fail "Expected built app at $BUILT_APP"
    ditto "$BUILT_APP" "$STAGED_APP"
fi

python3 - "$STAGED_APP/Contents/Info.plist" "$VERSION" "$BUILD_NUMBER" "$MIN_MACOS" <<'PY'
import plistlib, sys
p, sv, bv, mm = sys.argv[1:]
with open(p, "rb") as f: d = plistlib.load(f)
d.update({"CFBundleIdentifier": "do.claude.skymic.mac", "CFBundleName": "SkyMic",
          "CFBundleDisplayName": "SkyMic", "CFBundleExecutable": "SkyMic",
          "CFBundleShortVersionString": sv, "CFBundleVersion": bv, "LSMinimumSystemVersion": mm,
          "NSHumanReadableCopyright": "Copyright © 2026 Claude's World.",
          "NSMicrophoneUsageDescription": "SkyMic plays your iPad's audio into the SkyMic virtual audio device (or BlackHole 2ch fallback) and never captures your Mac's microphone."})
with open(p, "wb") as f: plistlib.dump(d, f, sort_keys=True)
PY

APP_RES="$STAGED_APP/Contents/Resources"; mkdir -p "$APP_RES"
cp "$REPO_ROOT/Apps/Mac/LICENSE" "$APP_RES/LICENSE-App.txt"
cp "$REPO_ROOT/Driver/BlackHole/LICENSE" "$APP_RES/LICENSE-BlackHole.txt"
cp "$REPO_ROOT/Driver/NOTICE" "$APP_RES/DRIVER-NOTICE.txt"
cp "$REPO_ROOT/Driver/installer/THIRD-PARTY-LICENSES.txt" "$APP_RES/THIRD-PARTY-LICENSES.txt"
cp "$LIC_DIR"/LICENSE-*.txt "$APP_RES/"
[ -s "$APP_RES/AppIcon.icns" ] || fail "SkyMic.app has no icon (AppIcon.icns)."
render_vars "$APP_RES/DRIVER-NOTICE.txt" "$APP_RES/THIRD-PARTY-LICENSES.txt"

for root in "$BUILT_DRIVER" "$STAGED_APP"; do
    find "$root" -type d -exec chmod 755 {} \;
    find "$root" -type f -exec chmod 644 {} \;
done
chmod 755 "$BUILT_DRIVER/Contents/MacOS/SkyMic"
find "$STAGED_APP/Contents/MacOS" -type f -exec chmod 755 {} \;
if [ -d "$STAGED_APP/Contents/Frameworks" ]; then
    while IFS= read -r f; do
        if file -b "$f" | grep -q "Mach-O"; then chmod 755 "$f"; fi
    done < <(find "$STAGED_APP/Contents/Frameworks" -type f)
fi
run_logged sign-driver-final codesign_one "$BUILT_DRIVER"

# 4. Inspect EVERY shipped Mach-O (incl. 64-bit fat, fail-closed, per-arch vtool)
run_logged verify-macho python3 - "$STAGED_APP" "$BUILT_DRIVER" "$BUILT_HELPER" "$TARGET_ARCHS" "$MIN_MACOS" <<'PY'
import pathlib, re, subprocess, sys
app, drv, hlp, req_s, max_s = sys.argv[1:]
req = sorted(set(req_s.split()))
pver = lambda v: tuple(([int(x) for x in re.findall(r"\d+", v)] + [0, 0, 0])[:3])
max_v = pver(max_s)
MAGICS = {b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
          b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}
machos = [pathlib.Path(hlp)]
for root in (pathlib.Path(app), pathlib.Path(drv)):
    for p in sorted(root.rglob("*")):
        if p.is_symlink() or not p.is_file(): continue
        with p.open("rb") as f: head = f.read(4)
        if head in MAGICS: machos.append(p)
if len(machos) < 3: raise SystemExit("ERROR: Expected >= 3 Mach-O binaries")
for m in machos:
    archs = set(subprocess.check_output(["lipo", "-archs", str(m)], text=True).split())
    if set(req) - archs: raise SystemExit(f"ERROR: {m} missing archs {sorted(set(req)-archs)} (has {sorted(archs)})")
    for a in req:
        vt = subprocess.check_output(["vtool", "-arch", a, "-show-build", str(m)], text=True)
        if not re.search(r"\bplatform\s+MACOS\b", vt): raise SystemExit(f"ERROR: {m} ({a}) missing platform MACOS")
        hits = re.findall(r"\bminos\s+([0-9]+(?:\.[0-9]+)*)", vt)
        if not hits or any(pver(mv) > max_v for mv in hits):
            raise SystemExit(f"ERROR: {m} ({a}) invalid minos {hits} > {max_s}")
    print(f"OK Mach-O: {m} archs={sorted(archs)}")
PY

# 5. Build, sign, verify, and (in --release) notarize/staple SkyMic-Uninstaller first, then embed in SkyMic.app
COMP="$STAGE_DIR/components"; RES="$STAGE_DIR/resources"; UN_SCRIPTS="$STAGE_DIR/un-scripts"
mkdir -p "$COMP" "$RES" "$UN_SCRIPTS"
cp "$BUILT_HELPER" "$UN_SCRIPTS/skymic-pkg-helper"; chmod 755 "$UN_SCRIPTS/skymic-pkg-helper"
cat >"$UN_SCRIPTS/postinstall" <<'SCRIPT'
#!/bin/sh
set -eu
H="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/skymic-pkg-helper"
"$H" preflight-uninstall
"$H" stop-app
fail=0
# If the driver is gone but its files could not be deleted fully, Core Audio must still restart below.
"$H" remove-bundle driver || { [ ! -e /Library/Audio/Plug-Ins/HAL/SkyMic.driver ] || exit 1; fail=1; }
"$H" remove-bundle app || fail=1
for id in do.claude.skymic.mac.pkg do.claude.skymic.driver.pkg do.claude.skymic.uninstaller.pkg; do
    if pkgutil --pkg-info "$id" >/dev/null 2>&1; then pkgutil --forget "$id" >/dev/null || fail=1; fi
    if pkgutil --pkg-info "$id" >/dev/null 2>&1; then echo "ERROR: Receipt $id remained." >&2; fail=1; fi
done
rc=0
"$H" restart-coreaudiod expect-absent 75 || rc=$?
if [ "$rc" -eq 4 ]; then [ "$fail" -eq 0 ] && [ ! -e /Library/Audio/Plug-Ins/HAL/SkyMic.driver ] && [ ! -e /Applications/SkyMic.app ] && exit 0; exit 1; fi
[ "$rc" -eq 0 ] && [ "$fail" -eq 0 ]
SCRIPT
chmod 755 "$UN_SCRIPTS/postinstall"
run_logged pkgbuild-uninstaller pkgbuild --nopayload --scripts "$UN_SCRIPTS" \
    --identifier do.claude.skymic.uninstaller.pkg --version "$VERSION" "$COMP/skymic-uninstaller-component.pkg"

cp "$REPO_ROOT/Driver/installer/"*.html "$RES/"
cp "$REPO_ROOT/Driver/installer/distribution.xml" "$REPO_ROOT/Driver/installer/uninstaller-distribution.xml" "$STAGE_DIR/"
render_vars "$RES/readme.html" "$RES/uninstaller-welcome.html" "$STAGE_DIR/distribution.xml" "$STAGE_DIR/uninstaller-distribution.xml"
UNINSTALLER_PKG="$OUT_DIR/SkyMic-Uninstaller-${VERSION}.pkg"
finalize_pkg uninstaller "$STAGE_DIR/uninstaller-distribution.xml" "$UNINSTALLER_PKG"
cp "$UNINSTALLER_PKG" "$APP_RES/SkyMic-Uninstaller.pkg"
chmod 644 "$APP_RES/SkyMic-Uninstaller.pkg"
run_logged verify-embedded-uninstaller verify_embedded_uninstaller "$STAGED_APP" "$UNINSTALLER_PKG"

# 6. Sign SkyMic.app inside-out (sealing embedded uninstaller) & verify EXPECTED_TEAM_ID on every executable
sign_app_bundle() {
    if [ -d "$STAGED_APP/Contents/Frameworks" ]; then
        while IFS= read -r item; do codesign_one "$item" || return 1; done \
            < <(find "$STAGED_APP/Contents/Frameworks" -maxdepth 3 \( -name '*.dylib' -o -name '*.framework' \) | awk '{print length($0), $0}' | sort -rn | cut -d' ' -f2-)
    fi
    if [ -n "$DEVELOPER_ID_APPLICATION" ]; then codesign_one "$STAGED_APP" --entitlements "$REPO_ROOT/Driver/installer/SkyMic.entitlements" || return 1
    else codesign_one "$STAGED_APP" || return 1; fi
    codesign --verify --deep --strict --verbose=2 "$STAGED_APP" || return 1
}
run_logged sign-mac-app sign_app_bundle
verify_all_codesigns() {
    local targets=("$BUILT_HELPER" "$BUILT_DRIVER" "$STAGED_APP")
    if [ -d "$STAGED_APP/Contents/Frameworks" ]; then
        while IFS= read -r item; do targets+=("$item"); done \
            < <(find "$STAGED_APP/Contents/Frameworks" -maxdepth 3 \( -name '*.dylib' -o -name '*.framework' \))
    fi
    for t in "${targets[@]}"; do
        local info; info="$(codesign -dvv "$t" 2>&1)" || return 1
        grep -q "Authority=Developer ID Application:" <<<"$info" && grep -qx "TeamIdentifier=${EXPECTED_TEAM_ID}" <<<"$info" &&
            grep -q "Timestamp=" <<<"$info" && grep -Eq "flags=.*runtime" <<<"$info" || return 1
        codesign --verify --deep --strict --verbose=2 "$t" || return 1
    done
}
if [ "$RELEASE_MODE" = "1" ] || [ -n "$DEVELOPER_ID_APPLICATION" ]; then run_logged verify-codesign verify_all_codesigns; fi

# 7. Build, sign, verify, and notarize main installer package (SkyMic-<version>.pkg)
APP_EXEC_SHA256="$(shasum -a 256 "$STAGED_APP/Contents/MacOS/SkyMic" | awk '{print $1}')"
DRV_EXEC_SHA256="$(shasum -a 256 "$BUILT_DRIVER/Contents/MacOS/SkyMic" | awk '{print $1}')"
[[ "$APP_EXEC_SHA256" =~ ^[0-9a-f]{64}$ ]] && [[ "$DRV_EXEC_SHA256" =~ ^[0-9a-f]{64}$ ]] || fail "Failed to hash packaged executables."
APP_SCRIPTS="$STAGE_DIR/app-scripts"; DRV_SCRIPTS="$STAGE_DIR/drv-scripts"
mkdir -p "$APP_SCRIPTS" "$DRV_SCRIPTS"
for d in "$APP_SCRIPTS" "$DRV_SCRIPTS"; do cp "$BUILT_HELPER" "$d/skymic-pkg-helper"; chmod 755 "$d/skymic-pkg-helper"; done

cat >"$APP_SCRIPTS/preinstall" <<SCRIPT
#!/bin/sh
set -eu
H="\$(CDPATH='' cd -- "\$(dirname -- "\$0")" && pwd)/skymic-pkg-helper"
"\$H" preflight-install "${VERSION}" "${BUILD_NUMBER}"
"\$H" stop-app
SCRIPT
cat >"$DRV_SCRIPTS/preinstall" <<SCRIPT
#!/bin/sh
set -eu
"\$(CDPATH='' cd -- "\$(dirname -- "\$0")" && pwd)/skymic-pkg-helper" preflight-install "${VERSION}" "${BUILD_NUMBER}"
SCRIPT
cat >"$DRV_SCRIPTS/postinstall" <<SCRIPT
#!/bin/sh
set -eu
"\$(CDPATH='' cd -- "\$(dirname -- "\$0")" && pwd)/skymic-pkg-helper" postinstall "${VERSION}" "${BUILD_NUMBER}" "${APP_EXEC_SHA256}" "${DRV_EXEC_SHA256}" 75
SCRIPT
chmod 755 "$APP_SCRIPTS/preinstall" "$DRV_SCRIPTS/preinstall" "$DRV_SCRIPTS/postinstall"

pkgbuild --analyze --root "$APP_STAGE_ROOT" "$STAGE_DIR/app-c.plist" >/dev/null
pkgbuild --analyze --root "$DRIVER_STAGE_ROOT" "$STAGE_DIR/drv-c.plist" >/dev/null
python3 - "$STAGE_DIR/app-c.plist" "$STAGE_DIR/drv-c.plist" <<'PY'
import plistlib, sys
for p in sys.argv[1:]:
    with open(p, "rb") as f: items = plistlib.load(f)
    assert items, f"No bundle in {p}"
    for x in items: x.update({"BundleIsRelocatable": False, "BundleIsVersionChecked": True, "BundleOverwriteAction": "upgrade"})
    with open(p, "wb") as f: plistlib.dump(items, f)
PY

run_logged pkgbuild-app pkgbuild --root "$APP_STAGE_ROOT" --component-plist "$STAGE_DIR/app-c.plist" \
    --scripts "$APP_SCRIPTS" --ownership recommended --identifier do.claude.skymic.mac.pkg \
    --version "$VERSION" --install-location /Applications "$COMP/skymic-app.pkg"
run_logged pkgbuild-driver pkgbuild --root "$DRIVER_STAGE_ROOT" --component-plist "$STAGE_DIR/drv-c.plist" \
    --scripts "$DRV_SCRIPTS" --ownership recommended --identifier do.claude.skymic.driver.pkg \
    --version "$VERSION" --install-location /Library/Audio/Plug-Ins/HAL "$COMP/skymic-driver.pkg"

{
    printf 'SkyMic %s (%s)\nSource: %s\n\n' "$VERSION" "$RELEASE_TAG" "$CORRESPONDING_SOURCE_URL"
    cat "$REPO_ROOT/Driver/LICENSE"
    printf '\n\n=== BLACKHOLE LICENSE (VERBATIM) ===\n\n'; cat "$REPO_ROOT/Driver/BlackHole/LICENSE"
    printf '\n\n=== SKYMIC APP LICENSE (Apps/Mac/LICENSE) ===\n\n'; cat "$REPO_ROOT/Apps/Mac/LICENSE"
    printf '\n\n'; cat "$APP_RES/THIRD-PARTY-LICENSES.txt"
    for f in LICENSE-WebRTC.txt LICENSE-LiveKitWebRTC.txt LICENSE-WebRTC-Parts.txt LICENSE-Apache-2.0.txt LICENSE-LLVM-Exception.txt; do
        printf '\n\n=== %s ===\n\n' "$f"; cat "$LIC_DIR/$f"
    done
} >"$RES/LICENSE.txt"

INSTALLER_PKG="$OUT_DIR/SkyMic-${VERSION}.pkg"
finalize_pkg installer "$STAGE_DIR/distribution.xml" "$INSTALLER_PKG"
echo "[installer] Built: $INSTALLER_PKG, $UNINSTALLER_PKG (source: $CORRESPONDING_SOURCE_URL)"
