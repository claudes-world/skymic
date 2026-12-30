#!/bin/bash
# Builds the iPad app and sends it to TestFlight. Run on a macOS build host over SSH:
#   scripts/testflight.sh                  archive, export, upload, beta group and tester
#   SKIP_UPLOAD=1 scripts/testflight.sh    stop at the verified .ipa; needs no app record
#
# Configuration is read from environment variables or from scripts/release.env
# (override path with RELEASE_CONFIG). See scripts/release.env.example.
# Prints a few lines. The full logs are in $RELEASE_DIR/<build number>/.
set -euo pipefail
umask 077
export PATH="/opt/homebrew/bin:$PATH"

cd "$(dirname "$0")/.."
RELEASE_CONFIG="${RELEASE_CONFIG:-scripts/release.env}"
if [ -f "$RELEASE_CONFIG" ]; then
  # shellcheck disable=SC1090
  set -a
  . "$RELEASE_CONFIG"
  set +a
fi

SCHEME="${SCHEME:-iPadMic}"
BUNDLE_ID_PREFIX="${BUNDLE_ID_PREFIX:-}"
APP_BUNDLE_ID="${APP_BUNDLE_ID:-${BUNDLE_ID_PREFIX:+${BUNDLE_ID_PREFIX}.skymic}}"
APPLE_TEAM_ID="${APPLE_TEAM_ID:-}"
INFO_PLIST="Apps/iPad/Info.plist"
TESTER_EMAIL="${TESTER_EMAIL:-}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
RELEASE_DIR="${RELEASE_DIR:-$HOME/skymic-release}"

SIGNING_ROOT="${SIGNING_ROOT:-$HOME/.skymic-signing}"
SIGNING_KEYCHAIN="${SIGNING_KEYCHAIN:-$SIGNING_ROOT/signing.keychain-db}"
SIGNING_HOME="${SIGNING_HOME:-$SIGNING_ROOT/home}"
OUT="$RELEASE_DIR/$BUILD_NUMBER"

fail() { echo "STOP: $1" >&2; exit 1; }
step() { # step <log name> <command...>: output to the log, and on failure the first error lines
  local log="$OUT/$1.log"; shift
  "$@" >"$log" 2>&1 && return 0
  grep -E 'error:|ERROR' "$log" | sort -u | head -5 >&2 || true
  fail "failed, see $log"
}
# HOME decides which keychains are searched: with this one only ours, so nothing can ask on the screen.
signing_xcodebuild() { HOME="$SIGNING_HOME" CFFIXED_USER_HOME="$SIGNING_HOME" xcodebuild "$@"; }

[ -f project.yml ] || fail "no project.yml in $PWD"
[ -n "$APPLE_TEAM_ID" ] && [ "$APPLE_TEAM_ID" != "YOUR_TEAM_ID" ] || fail "set APPLE_TEAM_ID in environment or scripts/release.env"
[ -n "$APP_BUNDLE_ID" ] || fail "set BUNDLE_ID_PREFIX or APP_BUNDLE_ID in environment or scripts/release.env"
if [ -z "${SKIP_UPLOAD:-}" ]; then
  [ -n "$TESTER_EMAIL" ] || fail "set TESTER_EMAIL in environment or scripts/release.env"
fi
[[ "$BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || fail "bad BUILD_NUMBER $BUILD_NUMBER"
[ ! -e "$OUT" ] || fail "$OUT exists; a build number is used once"

[ -n "${SKIP_UPLOAD:-}" ] || python3 scripts/provision.py require-app
mkdir -p "$OUT"
python3 scripts/provision.py provision | tee "$OUT/provision.log"
PROFILE_UUID="$(sed -n "s/^profile .*(\(.*\))$/\1/p" "$OUT/provision.log")"
CERT_SHA1="${SIGNING_CERT_SHA1:-}"
if [ -z "$CERT_SHA1" ] && [ -n "${SIGNING_CERT_PIN_FILE:-}" ]; then
  CERT_SHA1="$(python3 -c 'import json,os,sys; print(json.load(open(os.path.expanduser(sys.argv[1])))["certificate_sha1"].strip().upper())' "$SIGNING_CERT_PIN_FILE")"
fi
[ -n "$CERT_SHA1" ] && [ "$CERT_SHA1" != "0000000000000000000000000000000000000000" ] || fail "set SIGNING_CERT_SHA1 in environment or scripts/release.env"

# --- Project and build number --------------------------------------------------------------------------------------
cp project.yml "$OUT/project.yml.before"
trap 'cp "$OUT/project.yml.before" project.yml; [ -f "$OUT/Info.plist.before" ] && cp "$OUT/Info.plist.before" "$INFO_PLIST"; security lock-keychain "$SIGNING_KEYCHAIN" >/dev/null 2>&1 || true' EXIT
python3 - "$APP_BUNDLE_ID" "${BUNDLE_ID_PREFIX:-}" <<'PY'
import pathlib, re, sys
bundle_id, prefix = sys.argv[1], sys.argv[2]
p = pathlib.Path("project.yml")
txt = p.read_text(encoding="utf-8")
if prefix:
    txt, _ = re.subn(
        r"^(\s*BUNDLE_ID_PREFIX:\s*)([^\n]+)",
        r"\g<1>" + prefix,
        txt,
        count=1,
        flags=re.MULTILINE,
    )
# Update only the iPadMic target's PRODUCT_BUNDLE_IDENTIFIER (leave Swift package targets untouched).
updated, n = re.subn(
    r"(^  iPadMic:\n(?:.*\n)*?        PRODUCT_BUNDLE_IDENTIFIER:\s*)([^\n]+)",
    r"\g<1>" + bundle_id,
    txt,
    count=1,
    flags=re.MULTILINE,
)
if n != 1:
    raise SystemExit("Could not locate iPadMic PRODUCT_BUNDLE_IDENTIFIER in project.yml")
p.write_text(updated, encoding="utf-8")
PY
step xcodegen xcodegen generate --spec project.yml
PROJECT="$(sed -n 's/^name: *//p' project.yml).xcodeproj"
[ -f "$INFO_PLIST" ] || fail "xcodegen made no $INFO_PLIST"
cp "$INFO_PLIST" "$OUT/Info.plist.before"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$INFO_PLIST"

# --- Archive -------------------------------------------------------------------------------------------------------
# The profile goes to the app target only: a Swift package target stops the build when given one.
cat >"$OUT/signing.xcconfig" <<XCCONFIG
CODE_SIGN_STYLE = Manual
DEVELOPMENT_TEAM = $APPLE_TEAM_ID
CODE_SIGN_IDENTITY = $CERT_SHA1
OTHER_CODE_SIGN_FLAGS = --keychain $SIGNING_KEYCHAIN
RELEASE_PROFILE_$SCHEME = $PROFILE_UUID
PROVISIONING_PROFILE_SPECIFIER = \$(RELEASE_PROFILE_\$(TARGET_NAME))
CURRENT_PROJECT_VERSION = $BUILD_NUMBER
XCCONFIG
echo "archiving   $SCHEME build $BUILD_NUMBER"
step archive signing_xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -destination generic/platform=iOS -derivedDataPath "$RELEASE_DIR/DerivedData" \
  -archivePath "$OUT/$SCHEME.xcarchive" -xcconfig "$OUT/signing.xcconfig" archive

# --- Export --------------------------------------------------------------------------------------------------------
cat >"$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>teamID</key><string>$APPLE_TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>$CERT_SHA1</string>
  <key>provisioningProfiles</key><dict><key>$APP_BUNDLE_ID</key><string>$PROFILE_UUID</string></dict>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict></plist>
PLIST
step export signing_xcodebuild -exportArchive -archivePath "$OUT/$SCHEME.xcarchive" \
  -exportPath "$OUT/export" -exportOptionsPlist "$OUT/ExportOptions.plist"
IPAS=("$OUT"/export/*.ipa)
IPA="${IPAS[0]}"
python3 scripts/provision.py verify "$IPA" "$BUILD_NUMBER"
echo "ipa         $IPA"
if [ -n "${SKIP_UPLOAD:-}" ]; then echo "SKIP_UPLOAD is set, nothing was uploaded"; exit 0; fi

# --- Upload --------------------------------------------------------------------------------------------------------
[ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] || fail "set ASC_KEY_ID and ASC_ISSUER_ID for upload"
altool() (
  # Point xcrun altool at the directory containing AuthKey_<ASC_KEY_ID>.p8 via API_PRIVATE_KEYS_DIR if provided.
  if [ -n "${ASC_KEY_PATH:-}" ]; then
    API_PRIVATE_KEYS_DIR="$(dirname "$ASC_KEY_PATH")" xcrun altool "$1" -f "$IPA" -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  else
    xcrun altool "$1" -f "$IPA" -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  fi
)
step validate altool --validate-app
step upload altool --upload-app
grep -q "UPLOAD SUCCEEDED" "$OUT/upload.log" || fail "no success line from Apple, see $OUT/upload.log"
echo "uploaded    build $BUILD_NUMBER; Apple needs about 5 to 15 minutes"

# --- Beta group and tester -----------------------------------------------------------------------------------------
# A new app has no beta group, and a build is invisible in TestFlight until a tester is in one.
python3 scripts/provision.py beta "$TESTER_EMAIL"
