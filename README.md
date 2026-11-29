# Orbit

Private macOS menu-bar hub for sharing audio, files and screens with my Android devices over the LAN. See `docs/PLAN.md`.

## Build
Requires Xcode 16+ and `brew install xcodegen`.
```
xcodegen generate
xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Debug -derivedDataPath build.noindex build
swift test --package-path Packages/OrbitKit
scripts/build.sh <version> <build>   # Release build with injected version
```

## Install
Download the DMG from Releases. The app is self-signed (not notarized): right-click -> Open the first time, or run `xattr -dr com.apple.quarantine /Applications/Orbit.app`. Release setup: `docs/SIGNING.md`.
