#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

FAIL=0

# Product targets must never write or record audio to disk.
FORBIDDEN_AUDIO_APIS='AVAudioFile|ExtAudioFile|AudioFileCreate|AudioFileWrite|AVAudioRecorder|AVAssetWriter'
if grep -rnE "$FORBIDDEN_AUDIO_APIS" Apps Packages --include='*.swift' --include='*.c' --include='*.h' --include='*.m' 2>/dev/null; then
    echo "ERROR: Forbidden audio file API found in product code." >&2
    FAIL=1
fi

# Never write default Core Audio devices.
FORBIDDEN_DEFAULTS='kAudioHardwarePropertyDefault'
if grep -rnE "$FORBIDDEN_DEFAULTS" Apps Packages --include='*.swift' --include='*.c' --include='*.h' --include='*.m' 2>/dev/null; then
    echo "ERROR: Forbidden default audio device property found in product code." >&2
    FAIL=1
fi

# No installTap in capture code.
if grep -rn 'installTap' Packages/MicAudio Apps/iPad --include='*.swift' 2>/dev/null; then
    echo "ERROR: installTap is forbidden in MicCapture / iPad app." >&2
    FAIL=1
fi

# Product UI copy must not contain placeholder/test wording.
FORBIDDEN_UI_WORDS='\b(demo|test build|mock|unverified)\b'
if grep -rniE "$FORBIDDEN_UI_WORDS" Apps/iPad/App Apps/iPad/Views --include='*.swift' 2>/dev/null; then
    echo "ERROR: Forbidden placeholder wording found in iPad UI code." >&2
    FAIL=1
fi

if [ "$FAIL" -ne 0 ]; then
    exit 1
fi

echo "check-rules: OK"
