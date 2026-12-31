#!/usr/bin/env bash
# ==============================================================================
# Xcode Cloud Post-Clone Script for PostureFlow (macOS)
# ==============================================================================
# Executed automatically by Xcode Cloud after cloning the repository.
# Ensures PostureFlow.xcodeproj is regenerated cleanly from macos/project.yml
# whenever xcodegen is available, and logs SDK/toolchain diagnostics.
# ==============================================================================

set -euo pipefail

echo "[PostureFlow][Xcode Cloud] Post-clone hook started"
echo "  CI_PRIMARY_REPOSITORY_PATH: ${CI_PRIMARY_REPOSITORY_PATH:-unset}"
echo "  CI_WORKFLOW:                ${CI_WORKFLOW:-unset}"
echo "  CI_XCODE_PROJECT:           ${CI_XCODE_PROJECT:-unset}"
echo "  Xcode Version:              $(xcodebuild -version | tr '\n' ' ')"

REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
MACOS_DIR="$REPO_ROOT/macos"

if [ -f "$MACOS_DIR/project.yml" ]; then
    if ! command -v xcodegen >/dev/null 2>&1; then
        echo "[PostureFlow][Xcode Cloud] Installing xcodegen via Homebrew..."
        HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen
    fi

    echo "[PostureFlow][Xcode Cloud] Regenerating PostureFlow.xcodeproj from project.yml..."
    (cd "$MACOS_DIR" && xcodegen generate --spec project.yml)
fi

echo "[PostureFlow][Xcode Cloud] Post-clone setup complete."
