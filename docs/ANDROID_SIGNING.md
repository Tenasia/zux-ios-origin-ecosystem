# Android release signing

Releases are signed with a keystore only you hold. Android refuses to update an app signed with a different key, so **if you lose this file every device must uninstall and reinstall Orbit.** Back it up (password manager attachment, encrypted drive) before the first release.

## One-time setup

```sh
mkdir -p ~/.orbit-signing && chmod 700 ~/.orbit-signing
PW="$(openssl rand -base64 24)"
security add-generic-password -a "$USER" -s "Orbit Android keystore password" -w "$PW"
"$(brew --prefix openjdk@21)/bin/keytool" -genkeypair -keyalg EC -groupname secp256r1 -validity 10000 \
  -alias orbit -keystore ~/.orbit-signing/orbit-android.jks \
  -storepass "$PW" -keypass "$PW" -dname "CN=Orbit, O=Tenasia"
unset PW
```

The release script reads:

| Env var | Default |
|---|---|
| `ORBIT_KEYSTORE` | `~/.orbit-signing/orbit-android.jks` |
| `ORBIT_KEYSTORE_PASSWORD` | keychain item "Orbit Android keystore password" |
| `ORBIT_KEY_ALIAS` | `orbit` |

Store and key password are the same value. Then `scripts/release-android.sh <version>` (`DRY_RUN=1` to build and verify without publishing).
