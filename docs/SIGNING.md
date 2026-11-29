# Signing and release setup (one-time, done by you)

Orbit is signed with a stable self-signed certificate (no Apple Developer Program). Keeping the same identity across releases preserves macOS permission grants and lets Sparkle accept updates. If you lose the `.p12`, you must reinstall manually and re-grant permissions.

## 1. Create the certificate
Keychain Access -> Certificate Assistant -> Create a Certificate...
- Name: `Orbit Self-Signed`
- Identity Type: Self Signed Root
- Certificate Type: Code Signing
- Validity: 3650 days

## 2. Export and store as secrets
1. In Keychain Access (login keychain, My Certificates), right-click `Orbit Self-Signed` -> Export... -> `orbit.p12`, set a password.
2. Back up `orbit.p12` somewhere safe. Never commit it.
3. `base64 -i orbit.p12 | pbcopy`, then add the repo secret `MACOS_CERT_P12_BASE64`.
4. Add the repo secret `MACOS_CERT_PASSWORD` (the export password).

## 3. Sparkle keys
Build once so the Sparkle tools are fetched, then:
```
SPARKLE_BIN=$(find build/SourcePackages/artifacts -name generate_keys -type f | head -1)
"$SPARKLE_BIN"                 # creates the key in your login Keychain, prints the public key
"$SPARKLE_BIN" -x sparkle_private.key   # exports the private key
```
- Put the printed public key in `project.yml` (`SUPublicEDKey`, replacing `REPLACE_WITH_SPARKLE_PUBLIC_KEY`) and commit.
- Add the contents of `sparkle_private.key` as the repo secret `SPARKLE_ED_PRIVATE_KEY`, then delete the file (back it up first; never commit it).

## 4. GitHub Pages
Push a release once (the workflow creates the `gh-pages` branch), then Settings -> Pages -> Source: `gh-pages` / root. The feed is `https://tenasia.github.io/zux-ios-origin-ecosystem/appcast.xml`.

## 5. Release
`git tag v0.0.1 && git push origin v0.0.1`. The workflow builds, signs, publishes the DMG and zip, and updates the appcast.

## First install on a Mac
The app is not notarized. Right-click -> Open on first launch, or:
```
xattr -dr com.apple.quarantine /Applications/Orbit.app
```
Sparkle updates afterwards install without prompts.
