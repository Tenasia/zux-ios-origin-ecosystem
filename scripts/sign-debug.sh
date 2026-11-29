#!/usr/bin/env bash
# Re-signs a Debug build with the stable "Orbit Self-Signed" identity, inside-out like release.sh, so the System Audio Recording
# permission (tied to the code signature) survives rebuilds. Usage: scripts/sign-debug.sh [path/to/Orbit.app]
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-build.noindex/Build/Products/Debug/Orbit.app}"
IDENTITY="${IDENTITY:-Orbit Self-Signed}"
security find-identity -p codesigning | grep -q "\"$IDENTITY\"" || { echo "error: signing identity '$IDENTITY' not found, see docs/SIGNING.md"; exit 1; }
sign() { codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$@"; }
SPK="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for x in "$SPK"/XPCServices/*.xpc "$SPK/Updater.app" "$SPK/Autoupdate"; do
  [ -e "$x" ] && sign "$x"
done
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign --entitlements Orbit/Orbit.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "signed $APP as '$IDENTITY'"
