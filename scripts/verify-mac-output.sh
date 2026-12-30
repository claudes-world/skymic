#!/usr/bin/env bash
set -euo pipefail

# Runs static checks, unit tests, offline AUConverter post-conversion verification
# (44.1 / 48 / 96 kHz + live 48 -> 96 kHz switch, no microphone permission required),
# and live BlackHole 2ch device checks at 44.1 kHz, 48 kHz, 96 kHz, plus one live
# rate change (48 -> 96 kHz) while defaults-watch observes all default Core Audio devices.
#
# Optional flags:
#   --verify-blackhole-input  (or VERIFY_BLACKHOLE_INPUT=1)
#       Enables in-memory read-back from BlackHole 2ch's input during live runs
#       (requires macOS microphone permission; REQUIRED for full live acceptance / exit 0).
#       Without this flag, live runs exit with code 3 and report "read-back not verified".
#   --no-live-audio
#       Runs static checks, unit tests, builds, and offline post-conversion checks only,
#       without opening live BlackHole audio hardware (exits 0 on pass).
#
# Always restores BlackHole 2ch's original nominal sample rate on exit/failure.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_SECONDS="${RUN_SECONDS:-3}"
LIVE_SECONDS="${LIVE_SECONDS:-5}"
VERIFY_BLACKHOLE_INPUT="${VERIFY_BLACKHOLE_INPUT:-0}"
NO_LIVE_AUDIO="${NO_LIVE_AUDIO:-0}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --verify-blackhole-input)
            VERIFY_BLACKHOLE_INPUT=1
            shift
            ;;
        --no-live-audio)
            NO_LIVE_AUDIO=1
            shift
            ;;
        -h|--help)
            echo "usage: $0 [--verify-blackhole-input] [--no-live-audio]"
            exit 0
            ;;
        *)
            echo "unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

LOG_DIR="${LOG_DIR:-/tmp/skymic-output-verify-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$LOG_DIR"

ORIG_RATE=""
WATCH_PID=""
LIVE_TONE_PID=""
BH_RATE_BIN=""
DEFAULTS_WATCH_VERIFIED=0

cleanup() {
    local exit_code=$?
    set +e

    if [ -n "$LIVE_TONE_PID" ] && kill -0 "$LIVE_TONE_PID" 2>/dev/null; then
        kill -TERM "$LIVE_TONE_PID" 2>/dev/null || true
        wait "$LIVE_TONE_PID" 2>/dev/null || true
    fi

    if [ -n "$ORIG_RATE" ] && [ -n "$BH_RATE_BIN" ] && [ -x "$BH_RATE_BIN" ]; then
        local cur_rate
        cur_rate="$("$BH_RATE_BIN" get 2>/dev/null || true)"
        if [ "$cur_rate" != "$ORIG_RATE" ]; then
            if "$BH_RATE_BIN" set "$ORIG_RATE" >>"$LOG_DIR/rate-restore.log" 2>&1; then
                echo "[cleanup] restored BlackHole2ch_UID rate to ${ORIG_RATE} Hz"
            else
                echo "[cleanup] ERROR: failed to restore BlackHole2ch_UID rate to ${ORIG_RATE} Hz (see $LOG_DIR/rate-restore.log)" >&2
                if [ "$exit_code" -eq 0 ] || [ "$exit_code" -eq 3 ]; then
                    exit_code=1
                fi
            fi
        fi
    fi

    if [ -n "$WATCH_PID" ] && kill -0 "$WATCH_PID" 2>/dev/null; then
        kill -TERM "$WATCH_PID" 2>/dev/null || true
        wait "$WATCH_PID" 2>/dev/null || true
        if [ -f "$LOG_DIR/defaults-watch.log" ]; then
            echo "[cleanup] defaults-watch tail:"
            tail -n 3 "$LOG_DIR/defaults-watch.log"
        fi
    fi

    echo "[logs] $LOG_DIR"
    exit "$exit_code"
}
trap cleanup EXIT INT TERM

echo "=== 1. Static rules check (Packages/MicOutput) ==="
if grep -rnE 'kAudioHardwarePropertyDefault|AVAudioFile|ExtAudioFile|AudioFileCreate|AudioFileWrite|AVAudioRecorder|AVAssetWriter|WebRTC|LiveKit' \
    "$REPO_ROOT/Packages/MicOutput" --include='*.swift' --include='*.c' --include='*.h' >"$LOG_DIR/rules.log" 2>&1; then
    echo "FAIL: forbidden API/selector found in Packages/MicOutput:" >&2
    cat "$LOG_DIR/rules.log" >&2
    exit 1
fi
echo "PASS: rules check clean"

echo "=== 2. Build and unit-test Packages/MicOutput, Tools/defaults-watch, and Tools/tone-out ==="
(cd "$REPO_ROOT/Packages/MicOutput" && swift test) >"$LOG_DIR/unit-tests.log" 2>&1
grep -E 'Executed [0-9]+ tests|Test Suite .* (passed|failed)' "$LOG_DIR/unit-tests.log" | tail -n 5
(cd "$REPO_ROOT/Tools/defaults-watch" && swift test) >"$LOG_DIR/defaults-watch-tests.log" 2>&1
grep -E 'Executed [0-9]+ tests|Test Suite .* (passed|failed)' "$LOG_DIR/defaults-watch-tests.log" | tail -n 5
(cd "$REPO_ROOT/Tools/tone-out" && swift test) >"$LOG_DIR/tone-out-tests.log" 2>&1
grep -E 'Executed [0-9]+ tests|Test Suite .* (passed|failed)' "$LOG_DIR/tone-out-tests.log" | tail -n 5

echo "=== 3. Build Tools/defaults-watch and Tools/tone-out ==="
(cd "$REPO_ROOT/Tools/defaults-watch" && swift build) >"$LOG_DIR/build-defaults-watch.log" 2>&1
(cd "$REPO_ROOT/Tools/tone-out" && swift build) >"$LOG_DIR/build-tone-out.log" 2>&1

DEFAULTS_WATCH_BIN="$(cd "$REPO_ROOT/Tools/defaults-watch" && swift build --show-bin-path)/defaults-watch"
TONE_OUT_BIN="$(cd "$REPO_ROOT/Tools/tone-out" && swift build --show-bin-path)/tone-out"
BH_RATE_BIN="$(cd "$REPO_ROOT/Tools/tone-out" && swift build --show-bin-path)/blackhole-rate"
echo "PASS: built defaults-watch, tone-out, blackhole-rate"

echo "=== 3b. Offline post-conversion verification (44.1 / 48 / 96 kHz + 48->96 switch, no mic permission) ==="
"$TONE_OUT_BIN" --verify-converter-only >"$LOG_DIR/converter-verify.log" 2>&1
grep -E 'converter_segment:|converter_verified:' "$LOG_DIR/converter-verify.log"

if [ "$NO_LIVE_AUDIO" -eq 1 ]; then
    echo "PASS: --no-live-audio checks succeeded (live BlackHole audio skipped)"
    exit 0
fi

echo "=== 4. Capture original BlackHole 2ch sample rate ==="
ORIG_RATE="$("$BH_RATE_BIN" get)"
echo "original BlackHole2ch_UID rate: ${ORIG_RATE} Hz"

echo "=== 5. Start defaults-watch ==="
READY_FILE="$LOG_DIR/defaults-watch.ready"
"$DEFAULTS_WATCH_BIN" --ready-file "$READY_FILE" >"$LOG_DIR/defaults-watch.log" 2>&1 &
WATCH_PID=$!

for _ in $(seq 1 50); do
    if [ -f "$READY_FILE" ]; then
        break
    fi
    if ! kill -0 "$WATCH_PID" 2>/dev/null; then
        echo "FAIL: defaults-watch exited prematurely" >&2
        cat "$LOG_DIR/defaults-watch.log" >&2
        exit 1
    fi
    sleep 0.1
done
if [ ! -f "$READY_FILE" ]; then
    echo "FAIL: timed out waiting for defaults-watch ready file" >&2
    exit 1
fi
head -n 2 "$LOG_DIR/defaults-watch.log"

verify_tone_log() {
    local log_file="$1"
    local expected_rate="$2"
    local min_rebuilds="${3:-0}"
    local is_live_switch="${4:-0}"

    local uid rate errors callbacks eff_rate rebuilds gap dur state left_rms right_rms conv_ok rb_ok
    uid="$(awk -F': ' '/^bound_device_uid:/ {print $2}' "$log_file" | tail -n 1)"
    rate="$(awk -F': ' '/^device_sample_rate_hz:/ {print $2}' "$log_file" | tail -n 1)"
    errors="$(awk '/^render_errors:/ {print $2}' "$log_file" | tail -n 1)"
    callbacks="$(awk -F': ' '/^callback_count:/ {print $2}' "$log_file" | tail -n 1)"
    eff_rate="$(awk -F': ' '/^effective_client_rate_hz:/ {print $2}' "$log_file" | tail -n 1)"
    rebuilds="$(awk -F': ' '/^rebuilds:/ {print $2}' "$log_file" | tail -n 1)"
    gap="$(awk -F': ' '/^longest_gap_ms:/ {print $2}' "$log_file" | tail -n 1)"
    dur="$(awk -F': ' '/^longest_callback_duration_ms:/ {print $2}' "$log_file" | tail -n 1)"
    state="$(awk -F': ' '/^device_state:/ {print $2}' "$log_file" | tail -n 1)"
    left_rms="$(awk -F': ' '/^left_rms_dbfs:/ {print $2}' "$log_file" | tail -n 1)"
    right_rms="$(awk -F': ' '/^right_rms_dbfs:/ {print $2}' "$log_file" | tail -n 1)"
    conv_ok="$(awk -F': ' '/^converter_verified:/ {print $2}' "$log_file" | tail -n 1)"
    rb_ok="$(awk -F': ' '/^readback_verified:/ {print $2}' "$log_file" | tail -n 1)"

    echo "  rate=${rate}Hz uid=${uid} callbacks=${callbacks} effClientRate=${eff_rate}Hz L=${left_rms}dBFS R=${right_rms}dBFS conv=${conv_ok} readback=${rb_ok} gap=${gap}ms dur=${dur} rebuilds=${rebuilds} errors=${errors} state=${state}"

    if [ "$uid" != "BlackHole2ch_UID" ]; then
        echo "FAIL: unexpected bound_device_uid=$uid" >&2
        exit 1
    fi
    if [ "$rate" != "$expected_rate" ]; then
        echo "FAIL: expected device_sample_rate_hz=$expected_rate, got $rate" >&2
        exit 1
    fi
    if [ "$errors" != "0" ]; then
        echo "FAIL: non-zero render_errors=$errors" >&2
        exit 1
    fi
    if [ "${callbacks:-0}" -le 0 ]; then
        echo "FAIL: callback_count=$callbacks" >&2
        exit 1
    fi
    if [ "${rebuilds:-0}" -lt "$min_rebuilds" ]; then
        echo "FAIL: expected rebuilds >= $min_rebuilds, got $rebuilds" >&2
        exit 1
    fi
    # Client format is always 48 kHz. Tighten window so 44,100 Hz ALWAYS fails.
    if [ "$is_live_switch" -eq 1 ]; then
        awk -v r="$eff_rate" 'BEGIN { if (r < 45000 || r > 50500) exit 1 }' || {
            echo "FAIL: effective client rate ${eff_rate} Hz outside strict live-switch 48 kHz window [45000, 50500]" >&2
            exit 1
        }
    else
        awk -v r="$eff_rate" 'BEGIN { if (r < 46500 || r > 49500) exit 1 }' || {
            echo "FAIL: effective client rate ${eff_rate} Hz outside strict 48 kHz window [46500, 49500]" >&2
            exit 1
        }
    fi
    # Verify both left and right channels are present (non-silent).
    awk -v l="${left_rms:--120}" -v r="${right_rms:--120}" 'BEGIN { if (l < -30.0 || r < -30.0) exit 1 }' || {
        echo "FAIL: missing or silent channel (left=${left_rms} dBFS, right=${right_rms} dBFS)" >&2
        exit 1
    }
    if [ "$conv_ok" != "pass" ]; then
        echo "FAIL: post-conversion AUConverter verification did not pass (converter_verified=${conv_ok})" >&2
        exit 1
    fi
    if [ "$VERIFY_BLACKHOLE_INPUT" -eq 1 ]; then
        if [ "$rb_ok" != "pass" ]; then
            echo "FAIL: BlackHole input read-back verification failed (readback_verified=${rb_ok})" >&2
            grep -E 'readback_segment:' "$log_file" >&2 || true
            exit 1
        fi
    else
        if [ "$rb_ok" != "read-back not verified" ]; then
            echo "FAIL: expected readback_verified='read-back not verified' when read-back is disabled, got '${rb_ok}'" >&2
            exit 1
        fi
    fi
}

run_fixed_rate() {
    local target_rate="$1"
    local log_file="$LOG_DIR/tone-${target_rate}.log"
    echo "=== 6. Device check at ${target_rate} Hz (${RUN_SECONDS}s) ==="
    "$BH_RATE_BIN" set "$target_rate" >>"$LOG_DIR/rate-changes.log" 2>&1
    local extra_args=()
    local expected_rc=3
    if [ "$VERIFY_BLACKHOLE_INPUT" -eq 1 ]; then
        extra_args+=(--verify-blackhole-input --expect-rates "$target_rate")
        expected_rc=0
    fi
    local rc=0
    "$TONE_OUT_BIN" --seconds "$RUN_SECONDS" ${extra_args[@]+"${extra_args[@]}"} >"$log_file" 2>&1 || rc=$?
    if [ "$rc" -ne "$expected_rc" ]; then
        echo "FAIL: tone-out at ${target_rate} Hz exited with code ${rc} (expected ${expected_rc}):" >&2
        tail -n 15 "$log_file" >&2
        if [ "$rc" -eq 0 ]; then
            exit 1
        fi
        exit "$rc"
    fi
    verify_tone_log "$log_file" "$target_rate" 0 0
}

run_fixed_rate 44100
run_fixed_rate 48000
run_fixed_rate 96000

echo "=== 7. Live rate change check: 48000 Hz -> 96000 Hz (${LIVE_SECONDS}s) ==="
"$BH_RATE_BIN" set 48000 >>"$LOG_DIR/rate-changes.log" 2>&1
LIVE_LOG="$LOG_DIR/tone-live-48k-to-96k.log"
LIVE_EXTRA_ARGS=()
LIVE_EXPECTED_RC=3
if [ "$VERIFY_BLACKHOLE_INPUT" -eq 1 ]; then
    LIVE_EXTRA_ARGS+=(--verify-blackhole-input --expect-rates "48000,96000")
    LIVE_EXPECTED_RC=0
fi
"$TONE_OUT_BIN" --seconds "$LIVE_SECONDS" ${LIVE_EXTRA_ARGS[@]+"${LIVE_EXTRA_ARGS[@]}"} >"$LIVE_LOG" 2>&1 &
LIVE_TONE_PID=$!

# Wait for tone-out to enter running state at 48 kHz before switching rate live.
STARTED_LIVE=0
for _ in $(seq 1 50); do
    if grep -qE 'state=running($|[^a-zA-Z])' "$LIVE_LOG" 2>/dev/null; then
        STARTED_LIVE=1
        break
    fi
    if ! kill -0 "$LIVE_TONE_PID" 2>/dev/null; then
        break
    fi
    sleep 0.1
done
if [ "$STARTED_LIVE" -ne 1 ]; then
    echo "FAIL: tone-out did not reach running state for live rate change test" >&2
    cat "$LIVE_LOG" >&2
    exit 1
fi

sleep 1.5
"$BH_RATE_BIN" set 96000 >>"$LOG_DIR/rate-changes.log" 2>&1
LIVE_RC=0
wait "$LIVE_TONE_PID" || LIVE_RC=$?
LIVE_TONE_PID=""
if [ "$LIVE_RC" -ne "$LIVE_EXPECTED_RC" ]; then
    echo "FAIL: live rate change tone-out exited with code ${LIVE_RC} (expected ${LIVE_EXPECTED_RC}):" >&2
    tail -n 15 "$LIVE_LOG" >&2
    if [ "$LIVE_RC" -eq 0 ]; then
        exit 1
    fi
    exit "$LIVE_RC"
fi

verify_tone_log "$LIVE_LOG" 96000 1 1
OBS_RATES="$(awk -F': ' '/^observed_device_rates_hz:/ {print $2}' "$LIVE_LOG" | tail -n 1)"
echo "  observed_device_rates_hz=${OBS_RATES}"
case ",$OBS_RATES," in
    *,48000,*,96000,*|*,48000,96000,*)
        ;;
    *)
        echo "FAIL: expected observed_device_rates_hz to contain 48000 then 96000, got $OBS_RATES" >&2
        exit 1
        ;;
esac

echo "=== 8. Restore original BlackHole 2ch rate (${ORIG_RATE} Hz) ==="
"$BH_RATE_BIN" set "$ORIG_RATE" >>"$LOG_DIR/rate-restore.log" 2>&1
RESTORED_RATE="$("$BH_RATE_BIN" get)"
if [ "$RESTORED_RATE" != "$ORIG_RATE" ]; then
    echo "FAIL: expected restored rate ${ORIG_RATE}, got ${RESTORED_RATE}" >&2
    exit 1
fi
echo "PASS: restored BlackHole2ch_UID rate to ${RESTORED_RATE} Hz"

echo "=== 9. Stop defaults-watch and verify zero default-device changes ==="
kill -TERM "$WATCH_PID" 2>/dev/null || true
set +e
wait "$WATCH_PID"
WATCH_EXIT=$?
set -e
WATCH_PID=""
tail -n 5 "$LOG_DIR/defaults-watch.log"
if [ "$WATCH_EXIT" -ne 0 ]; then
    echo "FAIL: defaults-watch verification failed (exit=$WATCH_EXIT)" >&2
    exit 1
fi
DEFAULTS_WATCH_VERIFIED=1
if [ "$VERIFY_BLACKHOLE_INPUT" -eq 1 ]; then
    echo "PASS: all Mac output checks succeeded (BlackHole read-back verified, defaults unchanged)"
    exit 0
else
    echo "INCOMPLETE: live output, converter, and defaults checks passed, but BlackHole read-back not verified (rerun with --verify-blackhole-input for full live acceptance)"
    exit 3
fi
