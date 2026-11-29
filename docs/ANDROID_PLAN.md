# Orbit for Android: implementation plan

> Written by Opus 5.5 (2026-11-29). **Implementer: Sonnet 5.5.** Same rules as `docs/PLAN.md` §6: tasks in order, every task ends with a **Verify** that must pass, one commit per task, nothing pushed, tagged or released without the user's go‑ahead.
> **The contract is `docs/PROTOCOL.md`.** The Mac app (v0.6.0) and `orbit-sim` already implement it. The Android app must interoperate with them byte for byte, and the golden vectors in PROTOCOL.md prove it.

---

## 0. Context

| Device | Model | OS | GMS | Kind |
|---|---|---|---|---|
| Lenovo Xiaoxin Pad Pro GT | TB710FU (PRC ROM, ZUXOS) | Android 16 / API 36 | **unknown; assume none** | `tablet` |
| iQOO Z9 Turbo | V2352A (OriginOS) | Android 16 / API 36 | present | `phone` |

- **One app for both devices.** `kind` = `tablet` when `smallestScreenWidthDp >= 600`, else `phone`.
- **No Google Play services dependency anywhere** (no ML Kit via GMS, no FCM, no Play Integrity, no Play Store). The tablet is a PRC ROM. Everything must work on AOSP APIs plus bundled libraries.
- **Distribution is outside the Play Store:** signed APKs on GitHub Releases plus an in‑app updater (A0).
- Both devices are paired for **wireless debugging** with this Mac. The **port changes** whenever wireless debugging restarts (the tablet's already has). Before device work: `adb mdns services` or Developer options → Wireless debugging → `adb connect <ip>:<port>`. If a device isn't reachable, stop and ask the user to reconnect it.

### Toolchain (checked 2026-11-29)
- **Present:** Android SDK at `~/Library/Android/sdk` (platforms 34 and 35, build-tools 34 and 35, platform-tools), `sdkmanager` from Homebrew, adb.
- **Missing:** JDK (`java_home` finds none), Gradle, Kotlin, Android Studio.
- **A0.1 installs, all without sudo:** `brew install openjdk@21 gradle`, then `sdkmanager "platforms;android-36" "build-tools;36.0.0"`. Point `JAVA_HOME` at the keg (`$(brew --prefix openjdk@21)/libexec/openjdk.jdk/Contents/Home`) in the build scripts, not in the user's shell profile. The Gradle **wrapper** gets committed, so builds never depend on the brew Gradle afterwards. Android Studio is not required.

### Decisions
| Concern | Choice | Why |
|---|---|---|
| Language/UI | Kotlin, Jetpack Compose, single Activity | Standard, minimal. |
| SDK levels | `minSdk 29`, `targetSdk 36`, `compileSdk 36` | AudioPlaybackCapture needs 29. Both devices are 36. |
| Package | `com.tenasia.orbit` | Matches the Mac bundle id. |
| Modules | `:protocol` (pure Kotlin/JVM, no Android) + `:app` | The protocol logic is unit-tested on the Mac's JVM in seconds, against PROTOCOL.md vectors. |
| JSON | kotlinx.serialization | Any key order, ignore unknown keys (PROTOCOL.md requirement). |
| Crypto | JDK/Conscrypt only: `AES/GCM/NoPadding`, `HmacSHA256`, `SHA-256` | No BouncyCastle needed. |
| Identity | **AndroidKeyStore** EC P‑256 key, with the self-signed cert Keystore generates itself | The key never leaves secure hardware. Fingerprint = SHA‑256 of the cert DER. **Risk:** that cert has no EKU, while PROTOCOL.md says serverAuth+clientAuth. The Mac pins by fingerprint, so this *should* be fine. A2.1 tests it first. Fallback: a software P‑256 key + an X.509 cert built with a tiny DER writer, stored encrypted with a Keystore AES key. |
| TLS | `SSLContext("TLSv1.3")` + a custom `X509KeyManager` (our Keystore key) + a pinning `X509TrustManager` | Mutual TLS as the Mac expects. |
| QR | ZXing core + CameraX (bundled, no GMS) | Works on the PRC tablet. A manual 6‑digit code entry is always available too. |
| Background | One foreground service `OrbitService` (types `connectedDevice` + `mediaProjection` while capturing) | Required on API 34+. OriginOS/ZUXOS kill anything else. |
| Versioning | `versionCode` = `git rev-list --count HEAD`, `versionName` from tag `android-vX.Y.Z` | Same monotonic scheme as the Mac. A separate tag prefix keeps the Mac and Android releases apart. |

---

## 1. Repository layout (target)

```
android/
├─ settings.gradle.kts, build.gradle.kts, gradle/libs.versions.toml, gradlew (+ wrapper jar)
├─ protocol/                 # pure Kotlin, JVM tests
│  └─ src/main/kotlin/orbit/protocol/{Frame,Message,Pairing,AudioPacket,JitterBuffer,ScreenFrame,Backoff,FileName}.kt
│  └─ src/test/kotlin/...    # golden vectors from docs/PROTOCOL.md, ported Swift test cases
└─ app/
   └─ src/main/kotlin/com/tenasia/orbit/
      ├─ OrbitApp.kt, MainActivity.kt, ui/ (Compose screens)
      ├─ service/OrbitService.kt           # foreground service, owns everything below
      ├─ net/{Identity,Discovery,PeerConnection,Hub}.kt
      ├─ files/{FileReceiver,FileSender,ShareActivity,DropTile}.kt
      ├─ audio/{CaptureSender,AudioReceiver}.kt
      ├─ screen/{ScreenSender}.kt
      └─ update/Updater.kt
scripts/release-android.sh   # local release, mirrors scripts/release.sh
```

---

## 2. Phases

### A0: Toolchain, skeleton, release pipeline
**A0.1 Toolchain.** Install as in §0. **Verify:** `java -version` (21) and `sdkmanager --list_installed` show android-36.

**A0.2 Skeleton.** A Gradle project in `android/`: `:protocol` and `:app`, a Compose "Orbit" screen showing the version and kind, and the committed Gradle wrapper. Add `android/.gitignore` (build, .gradle, local.properties, *.jks, *.keystore).
- **Verify:** `./gradlew :protocol:test :app:assembleDebug` succeeds. The debug APK installs and launches on **both** devices (`adb -s … install -r`, `am start`), and `adb shell dumpsys activity` shows it resumed. Report the kind each device detects (expect tablet and phone).

**A0.3 Release signing + local release script.**
- The user creates the release keystore (`keytool -genkeypair -keyalg EC -groupname secp256r1 -validity 10000 -alias orbit`), stored at `~/.orbit-signing/orbit-android.jks`. Its password goes in the login keychain as "Orbit Android keystore password", the same pattern as the Mac `.p12`. **Ask the user before creating it** (it's an identity). Back it up, because losing it means every device must uninstall and reinstall.
- `scripts/release-android.sh <version>`: clean tree check, then `assembleRelease` with signing from env/keychain, then `apksigner verify --print-certs`, then the SHA‑256 of the APK, then `gh release create android-v<version>` with `Orbit-<version>.apk`, then update `android.json` on `gh-pages`: `{versionCode, versionName, url, sha256, minSdk}`. Support `DRY_RUN=1` like the Mac script.
- **Verify:** dry run produces a signed APK, and `apksigner verify` shows the expected cert SHA‑256.

**A0.4 In-app updater.**
- Fetch `https://tenasia.github.io/zux-ios-origin-ecosystem/android.json` on launch, at most daily.
- If `versionCode` is higher, download over HTTPS into app storage, check the SHA‑256, and install via `PackageInstaller` session (`REQUEST_INSTALL_PACKAGES`). The user approves "Install unknown apps" once per device.
- Android itself refuses an update signed with a different key. That plus the hash check is the integrity story.
- **Verify:** release `android-v0.1.0` (with the user's go‑ahead), install it on both devices, then release `0.1.1`. The in‑app update prompt appears and installs on both. The user taps the system install confirmation, since that's their consent.

### A1: `:protocol` module (pure Kotlin, TDD)
Port the logic, not the platform glue. Write the vectors test first for each item.
1. `Frame`: `[u32 BE len][JSON]`, max 1 MiB, partial reads.
2. `Message`: sealed class keyed on `t`, every type in PROTOCOL.md §3/3.0/3.1/6, unknown types ignored, sorted-key encoder.
3. `Pairing`: HMAC proof per §2 (key = UTF‑8 code, msg = `"orbit-pair-v1"` ‖ fpMac ‖ fpPeer as raw 32‑byte fingerprints), plus the QR URI parser.
4. `AudioPacket`: §4 header, AES‑256‑GCM, nonce = salt ‖ 0x00000000 ‖ seq, AAD = header.
5. `JitterBuffer`: the same rules as the Swift one (target, adaptive 20–120 ms, drop rule, underrun = silence). Port the Swift test scenarios, including the 10‑minute ±0.1% drift.
6. `ScreenFrame`: §6 header encode/parse.
7. `Backoff`: the "Reconnecting" schedule.
8. `FileName`: sanitizer matching the Swift `FileName` (same test table).
- **Verify:** `./gradlew :protocol:test` passes, and **every golden vector in PROTOCOL.md** (hello, ping, pair_proof + HMAC, file_offer, drop_offer, audio packet, audio_offer/accept, screen_offer/accept, keyframe_req, screen frame header) encodes and decodes identically. Paste the count.

### A2: Identity, discovery, TLS, pairing, service
**A2.1 TLS spike first** (it's the biggest interop risk): a Keystore P‑256 key + its auto cert, then mutual TLS 1.3 to the **Mac Debug app** (`--data-dir`, `--start-pairing`) from an instrumented test or a debug button, then `hello` + `pair_proof` with the code read from `/usr/bin/log`. **If the Mac rejects the Keystore cert, switch to the fallback in §0 Decisions before going further.**
- **Verify:** the phone pairs with the Debug Mac. The Mac's temp `paired.json` lists it with `kind: phone`.

**A2.2** `Discovery` (`NsdManager`): browse `_orbit._tcp` continuously and advertise our own TXT (`id`, `name`, `kind`, `v`, `fp`). `Hub`: the control connection, ping every 5 s, a 15 s timeout, and the PROTOCOL.md reconnect rules (`Backoff`, skip the wait on Bonjour reappearance, stop on unpair or a pin mismatch). The Mac's port is never cached.

**A2.3 Pairing UX:** the Mac list from discovery, with "Pair" offering **Scan QR** (CameraX + ZXing, checking the QR `fp` against the TLS cert) or **Enter code**. Paired Macs are stored in app-private storage as `{id, name, fingerprint}`.

**A2.4 `OrbitService` + onboarding:**
- The service is a foreground service with a persistent notification showing connected or searching.
- Onboarding:
  - notifications permission (API 33+);
  - battery optimization exemption (`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`);
  - **vendor autostart screens**, best effort with fallback to app details:
    - iQOO/vivo: `com.vivo.permissionmanager` / `com.iqoo.secure`;
    - Lenovo ZUI: `com.zui.safecenter`;
  - a "lock in recents" hint.
- Check the current API 36 foreground-service type rules and their required permissions while implementing. Don't assume.
- **Verify (both devices, against the Debug Mac):**
  - both pair and show online;
  - killing and relaunching the Debug Mac reconnects within 5 s of its return;
  - screen off for 10 minutes on each device leaves it still connected afterwards (report what each ROM does);
  - a tampered pin is refused.

### A3: Files + Quick Drop
- **Share target:** `ACTION_SEND`/`SEND_MULTIPLE` (any type, plus text and links) goes to a picker of online Macs, then one `drop_offer` per share. Direct Share targets (`ShortcutManagerCompat` dynamic shortcuts for online Macs).
- **Quick Settings tile "Drop to Mac":** sends the newest screenshot (`MediaStore`, needs `READ_MEDIA_IMAGES`) or opens a tiny paste activity for text. Background clipboard reads are blocked on Android 10+, so don't attempt them.
- **Receiving:** auto‑accept from the paired Mac, saving to `Download/Orbit/` via `MediaStore.Downloads` (no storage permission on 29+). Sanitize names, write `.orbitpart`, check SHA‑256, and post a notification with Open. Text goes to the clipboard and a notification, and links open only on a tap.
- **Verify:**
  - Mac → device and device → Mac transfers of a 200 MB file on real Wi‑Fi with hashes matching (report MB/s);
  - a share of 3 photos gives one banner on the Mac;
  - text lands on the Mac clipboard;
  - a hostile name from the Mac side stays inside `Download/Orbit/`.

### A4: Audio, device → Mac (the headline feature)
- "Play on Mac" in the app and in the notification starts a MediaProjection consent. **The user taps it on every session on Android 14+**, which is a platform rule.
- Then `AudioPlaybackCaptureConfiguration` (USAGE_MEDIA, GAME, UNKNOWN) feeds `AudioRecord` at 48 kHz stereo PCM16. Make 10 ms frames, then `audio_offer`, then UDP packets per §4, paced by the capture clock.
- Document which apps refuse capture (an app can opt out with `allowAudioPlaybackCapture=false`).
- **Local playback:** test whether lowering device media volume changes the captured level. Offer "Mute this device while playing on Mac" only if capture is unaffected.
- **Verify:**
  - push a 1 kHz tone file and play it with the device's own player via `adb shell am start -a android.intent.action.VIEW`. **Ask the user first**, since the device will make sound; offer to lower media volume.
  - The Mac Debug app runs with `--mute-output --record-mix`. An FFT of the recording shows 1 kHz.
  - Both devices at once give two tones mixed.
  - Report latency (device timestamp vs Mac playout, using an NTP-style offset exchanged over ping).

### A5: Audio, Mac → device
- `audio_rx` in hello caps. On the Mac's `audio_offer`: pick a UDP port, key and salt, reply `audio_accept`, then jitter buffer, then `AudioTrack` (`PERFORMANCE_MODE_LOW_LATENCY`, 48 kHz stereo).
- **Verify:** the Mac Debug app with `--tap-pid` on a 1 kHz `afplay` (Move mode, silent on the Mac) plays on the device. Record on the device via a debug hook (write PCM to app storage, pull with adb) and run an FFT. Survives 5% loss.

### A6: Screen, device → Mac
- MediaProjection, then a `VirtualDisplay`, then `MediaCodec` H.264 with Surface input.
  - Encoder settings: `KEY_LOW_LATENCY` (API 30+), `KEY_REPEAT_PREVIOUS_FRAME_AFTER` (so a static screen still sends frames), an I‑frame every 2 s, and `PARAMETER_KEY_REQUEST_SYNC_FRAME` on `keyframe_req`.
  - The CSD (SPS/PPS) goes out as a §6 config frame, with output in Annex‑B. Cap the size at 1920 on the long side.
- **Rotation:** restart with new w/h as a new `screen_offer`. **Mac follow-up:** check that MirrorWindow handles a second offer or a size change in the same session (aspect update). File it as a Mac task if not.
- **Verify:** both devices mirror on the Mac at ≥ 30 fps on real Wi‑Fi. Report glass-to-glass latency by filming a stopwatch app on the device next to the Mac window (the user helps). Corrupt-frame recovery works via `keyframe_req`.

### A7: Mac screen → tablet (pairs with Mac Phase 7)
Done together with Mac Phase 7: the Mac `ScreenSender` (ScreenCaptureKit) plus an Android `ScreenReceiver` (`MediaCodec` decoder to a `SurfaceView`, fullscreen on the tablet). Plan it in detail when started.

### Later (not v1)
Touch/keyboard control of the device from the Mac (AccessibilityService `dispatchGesture`), clipboard sync, notification mirroring, Opus.

---

## 3. Risks

| Risk | Mitigation |
|---|---|
| Mac rejects AndroidKeyStore's auto cert (no EKU) | A2.1 spike first. Software key + DER cert fallback. |
| Tablet has no GMS | No GMS dependencies anywhere. ZXing bundled. |
| ROM kills the service (OriginOS/ZUXOS) | Foreground service, battery exemption, autostart onboarding. Measured in A2.4 Verify. |
| `NsdManager` flakiness on some ROMs | Keep browsing continuously. A manual "Connect to IP:port" debug entry. |
| MediaProjection consent every session | Platform rule. Make starting it a single tap from the notification. |
| Apps opting out of audio capture | Document it. Nothing to do. |
| Lost release keystore | Backup step in A0.3, like the Mac `.p12`. |
| Wireless debugging ports change | Re-discover with `adb mdns services`. Ask the user if a device is gone. |

---

## 4. Instructions for the implementer (Sonnet)
0. Before each phase, read `docs/BACKLOG.md`. That phase's Verify must also tick off (or file as bugs) the backlog items listed under it.
1. Follow `docs/PLAN.md` §6. Additionally: **never change `docs/PROTOCOL.md` semantics to make Android easier.** If the protocol is wrong, stop and report, because the Mac is already shipped.
2. Device tests: never install or uninstall anything on the devices except `com.tenasia.orbit`. Don't change device settings, tap system permission or consent dialogs, or play sound without the user's go‑ahead.
3. Mac tests: always use the Mac **Debug** app with `--data-dir=<temp>`, never touch `/Applications/Orbit.app`, and never kill it.
4. No full-screen Mac screenshots. Capture only Orbit windows by id. Device screenshots (`adb exec-out screencap`) are fine for the Orbit app's own screens only, never other apps.
