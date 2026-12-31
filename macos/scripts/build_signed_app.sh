#!/usr/bin/env bash
# ==============================================================================
# Signed & Notarized macOS App + System Extension Builder for PostureFlow
# ==============================================================================
# Usage:
#   APPLE_TEAM_ID=XXXXXXXXXX ./macos/scripts/build_signed_app.sh
#   APPLE_TEAM_ID=XXXXXXXXXX NOTARY_PROFILE=postureflow-notary ./macos/scripts/build_signed_app.sh
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$MACOS_DIR/dist-signed"

if [ -z "${APPLE_TEAM_ID:-}" ]; then
    echo "[-] APPLE_TEAM_ID is required (10-character Apple Developer Team ID)."
    echo "    Example: APPLE_TEAM_ID=ABCDE12345 ./macos/scripts/build_signed_app.sh"
    exit 1
fi

if ! [[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "[-] Invalid APPLE_TEAM_ID '$APPLE_TEAM_ID' (expected 10 uppercase alphanumeric characters)."
    exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
    echo "[-] xcodegen not found. Install with: brew install xcodegen"
    exit 1
fi

if [ -z "${DEVELOPER_DIR:-}" ]; then
    if [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
        export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    elif [ -d "/Applications/Xcode-beta.app/Contents/Developer" ]; then
        export DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer"
    fi
fi

echo "[1/4] Generating Xcode project from macos/project.yml..."
(cd "$MACOS_DIR" && xcodegen generate --spec project.yml)

echo "[2/4] Building Release PostureFlow.app + PostureFlowNetExtension..."
mkdir -p "$DIST_DIR"
xcodebuild \
    -project "$MACOS_DIR/PostureFlow.xcodeproj" \
    -scheme PostureFlowApp \
    -configuration Release \
    -derivedDataPath "$MACOS_DIR/.build-xcode" \
    APPLE_TEAM_ID="$APPLE_TEAM_ID" \
    DEVELOPMENT_TEAM="$APPLE_TEAM_ID" \
    CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-Developer ID Application}" \
    build

APP_PATH="$MACOS_DIR/.build-xcode/Build/Products/Release/PostureFlow.app"
if [ ! -d "$APP_PATH" ]; then
    echo "[-] Build succeeded but PostureFlow.app not found at $APP_PATH"
    exit 1
fi

rm -rf "$DIST_DIR/PostureFlow.app"
cp -R "$APP_PATH" "$DIST_DIR/PostureFlow.app"

echo "[3/4] Verifying code signature & embedded System Extension..."
codesign --verify --deep --strict --verbose=2 "$DIST_DIR/PostureFlow.app"

if [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "[4/4] Submitting to Apple Notary Service (profile: $NOTARY_PROFILE)..."
    ZIP_PATH="$DIST_DIR/PostureFlow-notarize.zip"
    rm -f "$ZIP_PATH"
    ditto -c -k --keepParent "$DIST_DIR/PostureFlow.app" "$ZIP_PATH"
    xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DIST_DIR/PostureFlow.app"
    rm -f "$ZIP_PATH"
    echo "[+] Notarized & stapled: $DIST_DIR/PostureFlow.app"
else
    echo "[4/4] Skipping notarization (set NOTARY_PROFILE=<keychain-profile> to notarize & staple)."
fi

echo ""
echo "[✔] Signed PostureFlow.app ready at: $DIST_DIR/PostureFlow.app"
echo "    Install into /Applications (required by macOS for System Extensions):"
echo "    sudo cp -R \"$DIST_DIR/PostureFlow.app\" /Applications/PostureFlow.app"
