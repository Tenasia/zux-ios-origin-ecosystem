#!/bin/bash
# Usage: scripts/release-android.sh <version>        e.g. scripts/release-android.sh 0.1.0
# Builds + signs the release APK, verifies the signature, creates GitHub Release android-v<version>
# with Orbit-<version>.apk, and writes android.json on gh-pages (the in-app updater's feed).
# Keystore: $ORBIT_KEYSTORE (default ~/.orbit-signing/orbit-android.jks), password in
# $ORBIT_KEYSTORE_PASSWORD or the login-keychain item "Orbit Android keystore password".
# Key alias: $ORBIT_KEY_ALIAS (default orbit). See docs/ANDROID_SIGNING.md.
# DRY_RUN=1 stops before publishing.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?usage: scripts/release-android.sh <version>}"
TAG="android-v$VERSION"
CODE="$((1000 + $(git rev-list --count HEAD)))"
REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"
export ORBIT_KEYSTORE="${ORBIT_KEYSTORE:-$HOME/.orbit-signing/orbit-android.jks}"
export ORBIT_KEY_ALIAS="${ORBIT_KEY_ALIAS:-orbit}"
export JAVA_HOME="${JAVA_HOME:-$(brew --prefix openjdk@21)/libexec/openjdk.jdk/Contents/Home}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"

[ -z "$(git status --porcelain)" ] || { echo "error: working tree not clean"; exit 1; }
[ -f "$ORBIT_KEYSTORE" ] || { echo "error: keystore $ORBIT_KEYSTORE not found, see docs/ANDROID_SIGNING.md"; exit 1; }
if [ -z "${ORBIT_KEYSTORE_PASSWORD:-}" ]; then
  ORBIT_KEYSTORE_PASSWORD="$(security find-generic-password -s "Orbit Android keystore password" -w 2>/dev/null)" \
    || { echo "error: no ORBIT_KEYSTORE_PASSWORD and no keychain item 'Orbit Android keystore password'"; exit 1; }
  export ORBIT_KEYSTORE_PASSWORD
fi
if [ "${DRY_RUN:-0}" != 1 ]; then
  [ -n "$(git branch -r --contains HEAD)" ] || { echo "error: push HEAD first (release tag points at it)"; exit 1; }
  if gh release view "$TAG" >/dev/null 2>&1; then echo "release $TAG already exists, nothing to do"; exit 0; fi
fi

echo "==> Orbit Android $VERSION (versionCode $CODE)"
rm -rf android/dist.noindex && mkdir -p android/dist.noindex
(cd android && ./gradlew --no-daemon -q :app:assembleRelease -PversionName="$VERSION" -PorbitReleaseCode="$CODE")
APK="android/dist.noindex/Orbit-$VERSION.apk"
cp android/app/build/outputs/apk/release/app-release.apk "$APK"

echo "==> Verifying signature"
APKSIGNER="$(ls -d "$ANDROID_HOME"/build-tools/*/apksigner | sort -V | tail -1)"
"$APKSIGNER" verify --print-certs "$APK"
SHA="$(shasum -a 256 "$APK" | cut -d' ' -f1)"
echo "SHA-256: $SHA"

if [ "${DRY_RUN:-0}" = 1 ]; then echo "DRY_RUN: built $APK, not publishing"; exit 0; fi

echo "==> GitHub release $TAG"
gh release create "$TAG" "$APK" --target "$(git rev-parse HEAD)" \
  --title "Orbit Android $VERSION" --generate-notes

echo "==> android.json on gh-pages"
PAGES="$(mktemp -d)/pages"
trap 'git worktree remove --force "$PAGES" 2>/dev/null || true' EXIT
if git ls-remote --exit-code --heads origin gh-pages >/dev/null; then
  git fetch -q origin gh-pages
  git worktree add -q -B gh-pages "$PAGES" origin/gh-pages
else
  git worktree add -q --orphan -b gh-pages "$PAGES"
fi
# Replaces the file: the feed only ever describes the latest release.
cat > "$PAGES/android.json" <<JSON
{"versionCode":$CODE,"versionName":"$VERSION","url":"https://github.com/$REPO/releases/download/$TAG/Orbit-$VERSION.apk","sha256":"$SHA","minSdk":29}
JSON
git -C "$PAGES" add android.json
git -C "$PAGES" commit -q -m "android.json: $VERSION"
git -C "$PAGES" push -q origin gh-pages
echo "==> Done: https://github.com/$REPO/releases/tag/$TAG"
