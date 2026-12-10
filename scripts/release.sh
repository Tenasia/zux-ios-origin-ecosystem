#!/bin/bash
# Usage: scripts/release.sh <version>        e.g. scripts/release.sh 0.0.1
# Builds, signs with the "Orbit Self-Signed" identity, packages DMG + zip, signs the zip
# for Sparkle, creates GitHub Release v<version>, and appends it to appcast.xml on gh-pages.
# Same script runs locally (Sparkle key from login Keychain) and in CI (SPARKLE_ED_PRIVATE_KEY).
# DRY_RUN=1 stops before publishing (IDENTITY=- allowed then, for testing without the cert).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?usage: scripts/release.sh <version>}"
TAG="v$VERSION"
IDENTITY="${IDENTITY:-Orbit Self-Signed}"
BUILD="$((1000 + $(git rev-list --count HEAD)))"   # exceeds older local builds; grows on main
REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"

[ -z "$(git status --porcelain)" ] || { echo "error: working tree not clean"; exit 1; }
if [ "${DRY_RUN:-0}" != 1 ]; then
  [ -n "$(git branch -r --contains HEAD)" ] || { echo "error: push HEAD first (release tag points at it)"; exit 1; }
  if gh release view "$TAG" >/dev/null 2>&1; then echo "release $TAG already exists, nothing to do"; exit 0; fi
fi
if [ "$IDENTITY" != "-" ]; then
  security find-identity -p codesigning | grep -q "\"$IDENTITY\"" \
    || { echo "error: signing identity '$IDENTITY' not found, see docs/SIGNING.md"; exit 1; }
fi

echo "==> Orbit $VERSION (build $BUILD)"
rm -rf build.noindex/Orbit.xcarchive dist.noindex && mkdir -p dist.noindex
xcodegen generate
# Archive unsigned: xcodebuild may reject an untrusted self-signed identity; we sign below.
xcodebuild archive -project Orbit.xcodeproj -scheme Orbit -configuration Release \
  -archivePath build.noindex/Orbit.xcarchive -derivedDataPath build.noindex -quiet \
  CODE_SIGNING_ALLOWED=NO MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD"
APP=dist.noindex/Orbit.app
cp -R build.noindex/Orbit.xcarchive/Products/Applications/Orbit.app "$APP"

echo "==> Signing (inside-out)"
sign() { codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$@"; }
SPK="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for x in "$SPK"/XPCServices/*.xpc "$SPK/Updater.app" "$SPK/Autoupdate"; do
  [ -e "$x" ] && sign "$x"
done
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign --entitlements Orbit/Orbit.entitlements "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Packaging"
ZIP="dist.noindex/Orbit-$VERSION.zip"; DMG="dist.noindex/Orbit-$VERSION.dmg"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
STAGE="$(mktemp -d)"; cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"  # drag target
hdiutil create -quiet -volname Orbit -srcfolder "$STAGE" -ov -format UDZO "$DMG"

echo "==> Sparkle signature"
SIGN_UPDATE="$(find build.noindex/SourcePackages/artifacts -name sign_update -type f | head -1)"
if [ -n "${SPARKLE_ED_PRIVATE_KEY:-}" ]; then
  SIG_ATTRS="$(echo "$SPARKLE_ED_PRIVATE_KEY" | "$SIGN_UPDATE" --ed-key-file - "$ZIP")"
else
  SIG_ATTRS="$("$SIGN_UPDATE" "$ZIP")"   # key from login Keychain
fi
echo "$SIG_ATTRS"
printf '%s\n' "$SIG_ATTRS" > dist.noindex/sparkle-signature.txt

if [ "${DRY_RUN:-0}" = 1 ]; then echo "DRY_RUN: built $DMG and $ZIP, not publishing"; exit 0; fi

echo "==> GitHub release $TAG"
gh release create "$TAG" "$DMG" "$ZIP" --target "$(git rev-parse HEAD)" \
  --title "Orbit $VERSION" --generate-notes

echo "==> appcast.xml on gh-pages"
PAGES="$(mktemp -d)/pages"
trap 'git worktree remove --force "$PAGES" 2>/dev/null || true' EXIT
if git ls-remote --exit-code --heads origin gh-pages >/dev/null; then
  git fetch -q origin gh-pages
  git worktree add -q -B gh-pages "$PAGES" origin/gh-pages
else
  git worktree add -q --orphan -b gh-pages "$PAGES"
fi
[ -f "$PAGES/appcast.xml" ] || cat > "$PAGES/appcast.xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Orbit</title>
  </channel>
</rss>
XML
VERSION="$VERSION" BUILD="$BUILD" SIG_ATTRS="$SIG_ATTRS" \
ZIP_URL="https://github.com/$REPO/releases/download/$TAG/Orbit-$VERSION.zip" \
PUB_DATE="$(date -u '+%a, %d %b %Y %H:%M:%S +0000')" \
python3 - "$PAGES/appcast.xml" <<'PY'
import os, sys
p = sys.argv[1]; e = os.environ
item = f"""    <item>
      <title>Version {e['VERSION']}</title>
      <pubDate>{e['PUB_DATE']}</pubDate>
      <sparkle:version>{e['BUILD']}</sparkle:version>
      <sparkle:shortVersionString>{e['VERSION']}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="{e['ZIP_URL']}" type="application/octet-stream" {e['SIG_ATTRS']} />
    </item>
"""
s = open(p).read()
assert "  </channel>" in s, "unexpected appcast.xml layout"
open(p, "w").write(s.replace("  </channel>", item + "  </channel>", 1))
PY
git -C "$PAGES" add appcast.xml
git -C "$PAGES" commit -q -m "appcast: $VERSION"
git -C "$PAGES" push -q origin gh-pages
echo "==> Done: https://github.com/$REPO/releases/tag/$TAG"
