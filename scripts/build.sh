#!/bin/bash
# Usage: scripts/build.sh <marketing-version> <build-number>
# Builds Release (ad-hoc signed) into build.noindex/Build/Products/Release/Orbit.app
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: build.sh <version> <build>}"
BUILD="${2:?usage: build.sh <version> <build>}"
xcodegen generate
xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Release \
  -derivedDataPath build.noindex \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" build
