# Orbit releases

Push changes to `main`, then push a new version tag such as `v0.8.1`.
The Orbit release workflow tests both platforms, signs the Mac and Android
builds, and publishes one GitHub release containing the DMG, ZIP, and APK.
A successful run also deploys the existing Sparkle appcast and Android feed
to GitHub Pages.

```sh
git switch main
git pull --ff-only
git tag v0.8.1
git push origin v0.8.1
```

The hosted runner reads the existing signing identities from environment
secrets in `orbit-release`, which is limited to version tags. GitHub Pages
uses GitHub Actions. The `gh-pages` branch keeps the feed history.

Applications verify the delivered artifacts using their existing signing
identities. Choose **Check for Updates…** under the Mac menu-bar panel's
more options or **Check for updates** under **App updates** in Android
Settings. Android may show the system installer confirmation.

Android debug builds use the developer's debug certificate. Keep those
builds on a separate test device or use the production APK when testing
updates from the published feed.
