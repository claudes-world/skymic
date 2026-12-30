#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Builds SkyMic.driver from a staged copy of verbatim upstream Driver/BlackHole/
# after cleanly applying every topic patch in Driver/patches/.
set -euo pipefail

DRIVER_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=config.env
source "$DRIVER_DIR/config.env"

OUT_DIR="${1:-$DRIVER_DIR/build}"
UPSTREAM_DIR="$DRIVER_DIR/BlackHole"
PATCHES_DIR="$DRIVER_DIR/patches"
PLIST_TEMPLATE="$DRIVER_DIR/Info.plist"
ICON_PATH="$DRIVER_DIR/$DRIVER_ICON_FILE"
LICENSE_PATH="$DRIVER_DIR/LICENSE"
NOTICE_PATH="$DRIVER_DIR/NOTICE"

for required in "$UPSTREAM_DIR/BlackHole/BlackHole.c" "$PLIST_TEMPLATE" "$ICON_PATH" "$LICENSE_PATH" "$NOTICE_PATH"; do
    if [ ! -f "$required" ]; then
        echo "ERROR: Missing required driver file: $required" >&2
        exit 1
    fi
done

if [ ! -d "$PATCHES_DIR" ]; then
    echo "ERROR: Missing patches directory: $PATCHES_DIR" >&2
    exit 1
fi

PATCH_FILES=()
while IFS= read -r p; do
    PATCH_FILES+=("$p")
done < <(find "$PATCHES_DIR" -maxdepth 1 -type f -name '*.patch' | LC_ALL=C sort)

if [ "${#PATCH_FILES[@]}" -eq 0 ]; then
    echo "ERROR: No *.patch files found in $PATCHES_DIR" >&2
    exit 1
fi

BUNDLE_PATH="$OUT_DIR/$DRIVER_BUNDLE_NAME"
STAGED_SRC_DIR="$OUT_DIR/patched-source"
CONTENTS_DIR="$BUNDLE_PATH/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
BINARY_PATH="$MACOS_DIR/$DRIVER_EXECUTABLE_NAME"

# Clean previous build outputs and stage a fresh copy of upstream source via Python
# (never edit Driver/BlackHole/ in place; no rm with shell variables).
python3 - "$BUNDLE_PATH" "$STAGED_SRC_DIR" "$UPSTREAM_DIR" <<'PY'
import pathlib, shutil, sys
bundle_path = pathlib.Path(sys.argv[1])
staged_src = pathlib.Path(sys.argv[2])
upstream = pathlib.Path(sys.argv[3])
for target in (bundle_path, staged_src):
    if target.exists():
        shutil.rmtree(target)
staged_src.parent.mkdir(parents=True, exist_ok=True)
shutil.copytree(upstream, staged_src)
PY

# Apply every patch strictly with zero fuzz; fail immediately if any does not apply cleanly.
for patch_file in "${PATCH_FILES[@]}"; do
    patch_name="$(basename "$patch_file")"
    echo "Applying driver patch: $patch_name"
    if ! patch -d "$STAGED_SRC_DIR" -p1 -N -F 0 -r - < "$patch_file"; then
        echo "ERROR: Driver patch failed to apply cleanly: $patch_name" >&2
        exit 1
    fi
done

SRC_FILE="$STAGED_SRC_DIR/BlackHole/BlackHole.c"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

ARCH_FLAGS=()
for arch in $DRIVER_ARCHS; do
    ARCH_FLAGS+=(-arch "$arch")
done

DEFINES=(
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
)

if [ -n "$BH_SAMPLE_RATES" ]; then
    DEFINES+=("-DkSampleRates=${BH_SAMPLE_RATES}")
fi

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"

xcrun clang \
    -bundle \
    "${ARCH_FLAGS[@]}" \
    -isysroot "$SDK_PATH" \
    -mmacosx-version-min="$DRIVER_MIN_MACOS" \
    -Os \
    -Wl,-dead_strip \
    "${DEFINES[@]}" \
    -framework Accelerate \
    -framework CoreAudio \
    -framework CoreFoundation \
    -o "$BINARY_PATH" \
    "$SRC_FILE"

python3 - "$PLIST_TEMPLATE" "$CONTENTS_DIR/Info.plist" "$DRIVER_SHORT_VERSION" "$DRIVER_BUILD_VERSION" "$DRIVER_BUNDLE_ID" "$DRIVER_EXECUTABLE_NAME" "$DRIVER_FACTORY_UUID" "$DRIVER_ICON_FILE" "$DRIVER_MIN_MACOS" <<'PY'
import pathlib, plistlib, sys

src, dst, short_ver, build_ver, bundle_id, exec_name, factory_uuid, icon_file, min_macos = sys.argv[1:]
with open(src, "rb") as f:
    plist = plistlib.load(f)

plist["CFBundleShortVersionString"] = short_ver
plist["CFBundleVersion"] = build_ver
plist["CFBundleIdentifier"] = bundle_id
plist["CFBundleExecutable"] = exec_name
plist["CFBundleName"] = exec_name
plist["CFBundleIconFile"] = icon_file
plist["LSMinimumSystemVersion"] = min_macos
plist["CFPlugInFactories"] = {factory_uuid: "BlackHole_Create"}
plist["CFPlugInTypes"] = {"443ABAB8-E7B3-491A-B985-BEB9187030DB": [factory_uuid]}

with open(dst, "wb") as f:
    plistlib.dump(plist, f, sort_keys=True)
PY

cp "$ICON_PATH" "$RESOURCES_DIR/$DRIVER_ICON_FILE"
cp "$LICENSE_PATH" "$RESOURCES_DIR/LICENSE"
cp "$NOTICE_PATH" "$RESOURCES_DIR/NOTICE"
# Embed corresponding-source tag/URL if requested by release packaging.
if [ -n "${CORRESPONDING_SOURCE_URL:-}" ]; then
    python3 - "$RESOURCES_DIR/NOTICE" "$CORRESPONDING_SOURCE_URL" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
url = sys.argv[2]
text = p.read_text(encoding="utf-8")
text = text.replace("{{CORRESPONDING_SOURCE_URL}}", url)
p.write_text(text, encoding="utf-8")
PY
fi

chmod 755 "$BINARY_PATH"
chmod 644 "$CONTENTS_DIR/Info.plist" "$RESOURCES_DIR/$DRIVER_ICON_FILE" "$RESOURCES_DIR/LICENSE" "$RESOURCES_DIR/NOTICE"

# Strip non-global local C function symbols (such as static BlackHole_* helpers)
# while preserving the exported CFPlugIn factory symbol _BlackHole_Create.
strip -x "$BINARY_PATH"

SIGN_IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
SIGN_ARGS=(--force)
if [ -n "$SIGN_IDENTITY" ]; then
    SIGN_ARGS+=(--options runtime --timestamp --sign "$SIGN_IDENTITY")
    echo "Signing $DRIVER_BUNDLE_NAME with Developer ID Application: $SIGN_IDENTITY"
else
    SIGN_ARGS+=(--sign -)
    echo "Signing $DRIVER_BUNDLE_NAME ad-hoc (DEVELOPER_ID_APPLICATION unset)"
fi
if [ -n "${SIGNING_KEYCHAIN:-}" ]; then
    SIGN_ARGS+=(--keychain "$SIGNING_KEYCHAIN")
fi

codesign "${SIGN_ARGS[@]}" "$BUNDLE_PATH"
codesign --verify --strict --verbose=2 "$BUNDLE_PATH"

# Verify clean branding and exported AudioServerPlugIn factory symbol.
if [ -e "$RESOURCES_DIR/BlackHole.icns" ]; then
    echo "ERROR: Forbidden BlackHole.icns found in output bundle" >&2
    exit 1
fi
if ! nm -gU "$BINARY_PATH" | grep -q "_BlackHole_Create"; then
    echo "ERROR: Exported factory symbol _BlackHole_Create missing from $BINARY_PATH" >&2
    exit 1
fi

# Verify no unexpected BlackHole / Existential strings remain in the compiled binary
# (only the exported CFPlugIn factory symbol _BlackHole_Create is permitted).
UNEXPECTED_STRINGS="$(strings - "$BINARY_PATH" | grep -iE 'blackhole|existential|dd658747-4b9a-4de8-a001-c6a2ef1bb235' | grep -v '^_*BlackHole_Create$' || true)"
if [ -n "$UNEXPECTED_STRINGS" ]; then
    echo "ERROR: Unexpected upstream branding strings found in $BINARY_PATH:" >&2
    echo "$UNEXPECTED_STRINGS" >&2
    exit 1
fi

plutil -lint "$CONTENTS_DIR/Info.plist" >/dev/null

echo "Built $BUNDLE_PATH (bundleID=$DRIVER_BUNDLE_ID, factoryUUID=$DRIVER_FACTORY_UUID, archs=$DRIVER_ARCHS, patches=${#PATCH_FILES[@]})"
