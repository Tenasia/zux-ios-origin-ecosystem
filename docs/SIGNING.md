# Signing and release setup (one-time, done by you)

Orbit is signed with a stable self-signed certificate (no Apple Developer Program). Keeping the same identity across releases preserves macOS permission grants and lets Sparkle accept updates. If you lose the `.p12`, you must reinstall manually and re-grant permissions.

## 1. Create the certificate
**Done on 2026-11-29 (from the command line).** `Orbit Self-Signed` (SHA-1 `9AAD68A9…3EF5`, valid until 2036-11-26) is in the login keychain. The `.p12` is at `~/.orbit-signing/orbit.p12`, and its password is in the login keychain under "Orbit p12 password" (`security find-generic-password -s "Orbit p12 password" -w`). **Back up both off this Mac.** The manual steps below are kept for reference.

Keychain Access -> Certificate Assistant -> Create a Certificate...
- Name: `Orbit Self-Signed`
- Identity Type: Self Signed Root
- Certificate Type: Code Signing
- Validity: 3650 days

## 2. Export and store as secrets
1. (Done: `~/.orbit-signing/orbit.p12`.) Manual way: in Keychain Access (login keychain, My Certificates), right-click `Orbit Self-Signed` -> Export... -> `orbit.p12`, set a password.
2. Back up `orbit.p12` somewhere safe. Never commit it.
3. `base64 -i ~/.orbit-signing/orbit.p12 | pbcopy`, then add the repo secret `MACOS_CERT_P12_BASE64`.
4. Add the repo secret `MACOS_CERT_PASSWORD` (the export password).

## 3. Sparkle keys
Build once so the Sparkle tools are fetched, then:
```
SPARKLE_BIN=$(find build.noindex/SourcePackages/artifacts -name generate_keys -type f | head -1)
"$SPARKLE_BIN"                 # creates the key in your login Keychain, prints the public key
"$SPARKLE_BIN" -x sparkle_private.key   # exports the private key
```
- Done on 2026-11-29: the key is in the login Keychain and its public half is in `project.yml`. Back up the private key (`-x` export). Losing it means installed copies can never update.
- Add the contents of `sparkle_private.key` as the repo secret `SPARKLE_ED_PRIVATE_KEY`, then delete the file (back it up first; never commit it).

## 4. GitHub Pages
Publish a release once (this creates the `gh-pages` branch), then Settings -> Pages -> Source: `gh-pages` / root. The feed is `https://tenasia.github.io/zux-ios-origin-ecosystem/appcast.xml`.

## 5. Release
Both paths run the same `scripts/release.sh`:
- **Locally (use this while GitHub Actions is unavailable):** commit and push your branch, then `scripts/release.sh 0.0.1`. It needs the `Orbit Self-Signed` cert in your login keychain (step 1), the Sparkle key in your Keychain (step 3) and `gh` logged in. Test without publishing: `DRY_RUN=1 scripts/release.sh 0.0.1`.
- **CI:** `git tag v0.0.1 && git push origin v0.0.1`. It needs the step 2 and step 3 secrets. If that version was already released locally, the workflow exits early with success.

The build number is the commit count (`git rev-list --count HEAD`), so local and CI builds agree. Release from `main` (or one linear branch) so the number only grows.

## First install on a Mac
The app is not notarized. Right-click -> Open on first launch, or:
```
xattr -dr com.apple.quarantine /Applications/Orbit.app
```
Sparkle updates afterwards install without prompts.
