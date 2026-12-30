#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:$PATH"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
XCODEGEN_VERSION="2.46.0"

if ! command -v brew >/dev/null 2>&1; then
    echo "Error: Homebrew is required to install xcodegen." >&2
    exit 1
fi

installed_version() {
    if command -v xcodegen >/dev/null 2>&1; then
        xcodegen --version | awk '{print $NF}'
    fi
}

CURRENT_VERSION="$(installed_version || true)"

if [ "$CURRENT_VERSION" != "$XCODEGEN_VERSION" ]; then
    if [ -d "$(brew --cellar)/xcodegen/${XCODEGEN_VERSION}" ]; then
        brew unlink xcodegen >/dev/null 2>&1 || true
        brew link --overwrite "xcodegen" >/dev/null 2>&1 || true
    elif [ -z "$CURRENT_VERSION" ]; then
        HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen
    else
        echo "Warning: xcodegen ${CURRENT_VERSION} is installed (pinned ${XCODEGEN_VERSION}); continuing with installed Homebrew xcodegen." >&2
    fi
fi

if brew list --versions xcodegen >/dev/null 2>&1; then
    if ! brew list --pinned | grep -qx "xcodegen"; then
        brew pin xcodegen >/dev/null 2>&1 || true
    fi
fi

cd "$REPO_ROOT"
xcodegen generate --spec project.yml
echo "Generated SkyMic.xcodeproj with xcodegen $(installed_version)."
