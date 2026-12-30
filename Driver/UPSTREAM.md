<!-- SPDX-License-Identifier: GPL-3.0-only -->
# Taking In a New Upstream BlackHole Release

`Driver/BlackHole/` holds a **verbatim subtree copy** (not a git submodule) of
[ExistentialAudio/BlackHole](https://github.com/ExistentialAudio/BlackHole) pinned
to a specific release tag and commit hash recorded in `Driver/UPSTREAM.PIN`.

Never edit files directly inside `Driver/BlackHole/`. Keep all SkyMic
configuration, packaging, icon artwork, and build scripts beside it in `Driver/`.
All fixes and custom branding hooks applied to BlackHole's code live as separate
topic patches in `Driver/patches/` (each with a `Subject / What / Why / Date /
Upstream` header) so they can be cleanly offered upstream to Existential Audio.
`Driver/build-driver.sh` copies `Driver/BlackHole/` to a build directory, applies
every patch in `Driver/patches/` with zero fuzz (`patch -p1 -N -F 0`), and fails
immediately if any patch does not apply cleanly.

## Known Upstream Ring Behavior Retained

Our patch `0007-reset-ring-state-and-lock-stop-check.patch` resets
`gLastOutputSampleTime` and `gIsBufferClear` when the first client starts IO and
when the last client stops IO, and checks `StopIO` running-count underflow inside
`gPlugIn_StateMutex`. A write gap inside a single continuously running stream
stays as in upstream BlackHole (the ring validates only `gLastOutputSampleTime`,
not per-interval write maps); see also `docs/KNOWN-LIMITS.md`.
Similarly, `0005-atomic-controls-and-clock-mutex.patch` keeps upstream
`BlackHole_GetZeroTimeStamp` and its short `gDevice_IOMutex` unchanged while
making mute/volume `_Atomic` and synchronizing clock writes under `gDevice_IOMutex`.

## Step-by-Step Upgrade Procedure

1. **Check the new upstream release tag and commit hash.**
   ```bash
   git ls-remote --tags https://github.com/ExistentialAudio/BlackHole.git
   ```
   Clone the chosen tag into a temporary directory outside the repo and inspect
   the commit hash, tag object, `CHANGELOG.md`, `LICENSE`, `README.md`,
   `BlackHole/BlackHole.plist`, and `BlackHole/BlackHole.c`:
   ```bash
   NEW_TAG="vX.Y.Z"
   TMP_DIR="$(mktemp -d)"
   git clone --depth 1 --branch "$NEW_TAG" https://github.com/ExistentialAudio/BlackHole.git "$TMP_DIR/BlackHole"
   NEW_COMMIT="$(git -C "$TMP_DIR/BlackHole" rev-parse HEAD)"
   ```

2. **Audit license, trademark terms, and build changes BEFORE copying.**
   - Diff `$TMP_DIR/BlackHole/LICENSE` against `Driver/BlackHole/LICENSE`. Confirm
     the license remains GPL-3.0 compatible and check for any new trademark or
     attribution clauses.
   - Diff `README.md` (section *Customizing BlackHole* / *Renaming BlackHole*),
     `BlackHole/BlackHole.plist`, `BlackHole.xcodeproj/project.pbxproj`, and
     `BlackHole/BlackHole.c` against the current `Driver/BlackHole/`.
   - Specifically verify:
     - Whether any preprocessor macro names changed (`kDriver_Name`,
       `kHas_Driver_Name_Format`, `kPlugIn_BundleID`, `kPlugIn_Icon`,
       `kDevice_Name`, `kDevice2_Name`, `kManufacturer_Name`,
       `kNumber_Of_Channels`, `kLatency_Frame_Size`, `kSampleRates`,
       `kDevice_IsHidden`, `kDevice2_IsHidden`, `kDevice_HasInput`,
       `kDevice_HasOutput`, `kDevice2_HasInput`, `kDevice2_HasOutput`).
     - Whether the exported factory symbol (`BlackHole_Create`) or
       `CFPlugInTypes` UUID (`443ABAB8-E7B3-491A-B985-BEB9187030DB`) changed.
     - Whether new frameworks or source files were added to the `BlackHole`
       target in `BlackHole.xcodeproj/project.pbxproj`.
     - Whether any new user-visible strings contain `"BlackHole"` or
       `"Existential Audio"` that must be overridden via `Driver/config.env`.
     - Whether upstream fixed mirror-device sample-rate configuration changes or
       stream ownership on `kObjectID_Device2` (re-test split mirror vs single
       device if changed).

3. **Replace `Driver/BlackHole/` verbatim (excluding `.git`).**
   ```bash
   rsync -a --delete --exclude='.git' "$TMP_DIR/BlackHole/" Driver/BlackHole/
   rm -rf "$TMP_DIR"
   ```
   Verify `git diff --stat Driver/BlackHole/` matches only the expected upstream
   changes and that no `.git` directory exists inside `Driver/BlackHole/`.

4. **Re-audit `Driver/patches/` and update SkyMic pin metadata and GPL notices.**
   - Check each patch in `Driver/patches/` against the new upstream release:
     drop any patch that Existential Audio has merged upstream, rebase any still-
     needed patch cleanly onto the new source (updating its `Upstream:` header and
     date), and run `Driver/tests/run-driver-proofs.sh` to re-verify.
   - Update `Driver/UPSTREAM.PIN` with the new `UPSTREAM_TAG`,
     `UPSTREAM_TAG_OBJECT`, `UPSTREAM_COMMIT`, and `VENDORED_DATE`.
   - Update `Driver/NOTICE` and `Driver/LICENSE` header with the new pinned tag,
     commit hash, copyright years, active patch list, and update date (GPL-3.0 §5(a)).
   - Update `Driver/build-driver.sh` / `Driver/config.env` / `Driver/Info.plist`
     only if step 2 found required macro, framework, or plist adjustments.
   - **Never** change SkyMic's `CFBundleIdentifier` (`do.claude.skymic.driver`),
     `CFPlugInFactories` UUID (`13891548-E3A0-491C-B157-BF6395F302E0`), or
     device UIDs without a deliberate migration plan.

5. **Rebuild and verify on macOS.**
   - Run `Driver/build-driver.sh` and `scripts/build-mac-installer.sh`.
   - Verify the built `SkyMic.driver` bundle contains no `BlackHole.icns`,
     no Existential Audio branding in `Info.plist`, and exports `_BlackHole_Create`
     as a universal (`arm64` + `x86_64`) Mach-O bundle.
   - Test on the macOS VM alongside an installed original `BlackHole2ch.driver`:
     - Fresh install via `.pkg`, verify `SkyMic` appears and original
       `BlackHole 2ch` still works, default devices unchanged.
     - Verify audio playback from SkyMic app arrives at the `SkyMic` input,
       including sample-rate changes (44.1 / 48 / 96 kHz) and sustained playback.
     - Verify upgrade install over a running version and clean uninstall.

6. **Commit the upstream bump cleanly.**
   Keep the verbatim `Driver/BlackHole/` update and `Driver/UPSTREAM.PIN` /
   `Driver/NOTICE` updates in a clear commit referencing the upstream tag and
   full commit hash.
