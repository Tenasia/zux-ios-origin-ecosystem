# Orbit: a private device ecosystem (Mac app first)

> Codename **Orbit** (rename anytime: it's in `project.yml`, the bundle ID and the Bonjour type).
> Written by Opus 5.5. **Implementer: Sonnet 5.5.** Do the tasks in order. Every task ends with a **Verify** step. A task isn't done until Verify passes. Commit after each task.

---

## 0. Context and constraints

| Device | OS | Role |
|---|---|---|
| MacBook (M4) | macOS 15+ | Hub. Built first. |
| Lenovo Xiaoxin Pad Pro GT (TB710FU) | ZUXOS, Android 16 / API 36 | Peer. Android app, later phase |
| iQOO Z9 Turbo (V2352A) | OriginOS, Android 16 / API 36 | Peer. Same Android app, later phase |

**Both peers run Android, so one Kotlin app covers both.** The Mac app and that Android app speak one wire protocol (§3). The protocol is the contract, so write it down before the Android app exists.

**Network assumption:** all devices sit on the same Wi‑Fi LAN. No cloud, no relay server, no accounts. Discovery uses Bonjour/mDNS. Data goes straight from device to device over the LAN.

### Decisions still open (defaults chosen; the user can override)
1. **Audio direction.** The request mentions both directions: "Mac audio shared to peripherals" and "music on phone plays on Mac". **Default: build both.** Device→Mac comes first (Phase 3), then Mac→device (Phase 5).
2. **Screen-share direction.** **Default: device→Mac mirroring first** (watch the phone or tablet in a Mac window), then Mac→tablet (Phase 7). An extended display on the tablet (Sidecar-like) is a stretch goal.
3. **Signing: DECIDED, no Apple Developer Program.** Sign every build with one **stable self‑signed code‑signing certificate** (made once, stored in GitHub Secrets). macOS ties permissions (TCC) to the signing identity, so a stable cert keeps Screen Recording / System Audio Recording / Local Network grants across updates. Plain ad‑hoc (`-`) signing changes identity on each build and resets them. The cost: no notarization, so the **first** install needs right‑click → Open (or `xattr -dr com.apple.quarantine /Applications/Orbit.app`). Sparkle updates after that install without prompts.

### Non-goals (v1)
Internet/remote use, more than one Mac, a Windows client, App Store distribution (incompatible with the private APIs and system audio capture used here), Bluetooth transport, clipboard sync and notification mirroring. The last two are good v2 candidates once the channel exists.

---

## 1. Architecture

```
┌──────────────────────── Orbit.app (macOS) ────────────────────────┐
│  SwiftUI: MenuBarExtra popover + Settings + Mirror windows        │
│  ───────────────────────────────────────────────────────────────  │
│  OrbitKit (Swift Package, all logic, unit-tested with `swift test`)│
│   Discovery   NWListener (advertise) / NWBrowser (browse)          │
│   Identity    P-256 key in Keychain + self-signed X.509 cert       │
│   Pairing     one-time code + channel-bound HMAC, pinned certs     │
│   Control     TLS 1.3 over TCP, length-prefixed JSON messages      │
│   AudioRx     UDP + AES-GCM → jitter buffer → AVAudioEngine mixer  │
│   AudioTx     Core Audio process tap → UDP + AES-GCM               │
│   Files       dedicated TLS TCP stream per transfer                │
│   ScreenRx    TLS TCP H.264/HEVC → VideoToolbox → display layer    │
│   ScreenTx    ScreenCaptureKit → VideoToolbox → TLS TCP            │
└────────────────────────────────────────────────────────────────────┘
          ▲ same Wi‑Fi LAN (Bonjour `_orbit._tcp`)
          ▼
   Android app (later): NsdManager, MediaProjection + AudioPlaybackCapture,
   MediaCodec, foreground service
```

**Key choices, and why they're the simplest that works:**

| Concern | Choice | Why / upgrade path |
|---|---|---|
| Project file | **XcodeGen** (`project.yml`) | An agent edits YAML, never `.pbxproj`. `xcodegen generate` in CI. |
| Logic location | **OrbitKit** SwiftPM package | `swift test` runs headless in CI. The app target stays thin. |
| Min macOS | **15.0** | Process taps need 14.2+. An M4 ships with 15+. |
| Sandbox | **Off**, hardened runtime **on** | Process taps, private virtual-display API and free file I/O. Notarization still works. |
| Control channel | TLS 1.3 / TCP, `[u32 BE length][UTF‑8 JSON]` | Trivial to write in Kotlin too. Protobuf only if messages get large. |
| Audio codec | **PCM s16le 48 kHz stereo** (1.5 Mbps) | Fine on a home LAN, with zero codec work. `shortcut:` add Opus (both platforms have it natively) if Wi‑Fi stutters. |
| Audio transport | UDP, AES‑256‑GCM per packet, key from control channel | Low latency. Late packets get dropped, never retransmitted. |
| Video transport | H.264 (HEVC optional) over **TLS TCP** | LAN loss is low (scrcpy does the same). `shortcut:` move to UDP+FEC only if latency hurts. |
| Updates | **Sparkle 2** + GitHub Releases + GitHub Actions | The standard for non‑App‑Store Mac apps. |

---

## 2. Repository layout (target)

```
orbit/
├─ project.yml                     # XcodeGen spec
├─ Orbit/                          # app target (thin)
│  ├─ OrbitApp.swift               # @main, MenuBarExtra, Settings
│  ├─ Views/                       # DeviceListView, DropZoneView, PairingView, MirrorWindow, SettingsView
│  ├─ AppModel.swift               # @Observable, owns OrbitKit services
│  ├─ Info.plist
│  └─ Orbit.entitlements
├─ Packages/OrbitKit/
│  ├─ Package.swift                # deps: apple/swift-certificates, apple/swift-crypto (if needed)
│  ├─ Sources/OrbitKit/{Discovery,Identity,Pairing,Control,AudioRx,AudioTx,Files,Screen}/
│  ├─ Sources/orbit-sim/           # CLI fake device for testing without the Android app
│  └─ Tests/OrbitKitTests/
├─ docs/PROTOCOL.md                # copy of §3, the source of truth for the Android app
├─ scripts/{build.sh,release.sh}
├─ .github/workflows/{ci.yml,release.yml}
└─ appcast.xml (served via GitHub Pages, `gh-pages` branch)
```

**`orbit-sim` matters.** No Android app exists yet, so every Mac feature gets verified end to end against this CLI running on the same Mac (localhost) or on a second Mac. It speaks the protocol from its own minimal code paths. Don't let it call the Mac app's internals, or protocol bugs will hide.

---

## 3. Wire protocol v1 (→ `docs/PROTOCOL.md`)

### 3.1 Discovery
- Bonjour service `_orbit._tcp`, TXT record: `id=<deviceId UUID>`, `name=<display name>`, `kind=mac|phone|tablet`, `v=1`, `fp=<first 16 hex chars of cert SHA‑256>`.
- Every device advertises *and* browses. The Mac's control port comes from the OS (port 0).
- Info.plist needs: `NSLocalNetworkUsageDescription`, `NSBonjourServices = [_orbit._tcp]`.

### 3.2 Identity and pairing
- Each device has a long‑term P‑256 key and a self‑signed cert (Mac: key in Keychain, cert built with `swift-certificates`; Android: AndroidKeyStore + BouncyCastle later).
- **Pairing (one time per device):**
  1. The Mac shows a QR code `orbit://pair?id=…&host=…&port=…&fp=<full cert sha256>&code=<6 digits>` plus the 6‑digit code as text.
  2. The peer connects over TLS and accepts any cert for this connection only. It checks the Mac's cert fingerprint against the `fp` from the QR (when scanned).
  3. Both sides send `pair_proof = HMAC‑SHA256(key=code, msg="orbit-pair-v1" ‖ fpMac ‖ fpPeer)`. A match on both sides means no man in the middle (channel binding).
  4. Both store `{deviceId, name, kind, certFingerprint}`. From then on, TLS verification **pins** that fingerprint and rejects anything else.
- The code expires after 2 minutes or one failed attempt. Lock out after 5 failures per minute.
- Unpair = delete the record on that side. The other side gets `unpair` if it's online.

### 3.3 Control channel
TLS 1.3, TCP. Frame = 4‑byte big‑endian length (max 1 MiB, larger means close the connection) + UTF‑8 JSON `{ "t": "<type>", ...fields }`.

| `t` | Direction | Fields | Purpose |
|---|---|---|---|
| `hello` | both | `id, name, kind, v, caps:[audio_tx,audio_rx,file,screen_tx,screen_rx]` | First frame after TLS |
| `pair_proof` | both | `mac` (hex) | Pairing only |
| `ping` / `pong` | both | `ts` | Every 5 s. 3 missed means disconnected |
| `audio_offer` | sender→receiver | `sid, rate:48000, ch:2, fmt:"s16le", frame_ms:10` | Wants to stream audio |
| `audio_accept` | receiver→sender | `sid, udp_port, key` (base64 32B), `salt` (base64 4B) | Receiver picks port and key |
| `audio_stop` | either | `sid` | |
| `file_offer` | sender→receiver | `fid, name, size, sha256` | One per file |
| `file_accept` / `file_reject` | receiver→sender | `fid, port` / `fid, reason` | Auto‑accept from paired devices (setting) |
| `file_done` | receiver→sender | `fid, ok` | After hash check |
| `screen_offer` | sender→receiver | `sid, codec:"h264"|"hevc", w, h, fps` | |
| `screen_accept` | receiver→sender | `sid, port` | |
| `screen_stop` | either | `sid` | |
| `unpair` | either | — | |
| `error` | either | `code, msg` | |

Unknown `t` values are ignored, not fatal, so the protocol can grow.

### 3.4 Audio packets (UDP)
```
plaintext header (12 B): magic "OA"(2) | ver=1(1) | flags(1) | seq u32 BE | ts u32 BE (sample index)
ciphertext: AES‑256‑GCM(key, nonce = salt(4) ‖ 0x00000000 ‖ seq(4) ... 12 B total, aad = header) of PCM payload (10 ms = 480 frames × 2 ch × 2 B = 1920 B)
tag (16 B)
```
- The receiver drops packets with a bad tag, or with `seq` older than the playout point.
- **Jitter buffer:** target 40 ms, adaptive 20 to 120 ms. Underrun means play silence. If depth stays above target + 30 ms for 1 s (clock drift), drop one 10 ms frame. `shortcut:` frame drop/insert instead of resampling, so expect a rare click. Upgrade to a tiny resampler if audible.

### 3.5 File stream
On `file_accept`, the sender opens a new TLS connection to `port` (same pinned cert), writes `[u32 len][JSON {fid}]`, then exactly `size` raw bytes, then closes. The receiver writes to `<name>.orbitpart`, checks the SHA‑256, renames, then sends `file_done`. On a name clash, append ` (1)`, ` (2)`… and never overwrite. Sanitize `name` (strip `/`, `..`, leading dots, control chars), because it's a trust boundary.

### 3.6 Screen stream
New TLS connection to `port`: frames of `[u32 len][u8 type: 0=config(SPS/PPS/VPS),1=keyframe,2=frame][u64 pts_us][payload Annex‑B]`. The receiver can send `{"t":"keyframe_req"}` on the control channel after a decode error.

---

## 4. Phases and tasks

Each task: **Goal → Files → Steps → Verify**. Use TDD for OrbitKit logic: write the failing test first.

### Phase 0: Scaffold + release pipeline (do first, so updates flow from day one)

**0.1 Project skeleton**
- Install the tools: `brew install xcodegen`.
- Create `project.yml`: app target `Orbit`, bundle ID `com.<user>.orbit`, deployment target macOS 15.0, `LSUIElement = YES` (menu‑bar app, no Dock icon by default), hardened runtime, sandbox off, local package `Packages/OrbitKit`, SPM dependency Sparkle `2.x`.
- Create a minimal `OrbitApp` with a `MenuBarExtra("Orbit", systemImage: "dot.radiowaves.left.and.right")` showing "No devices".
- Create the `OrbitKit` package with one placeholder test.
- **Verify:** `xcodegen generate && xcodebuild -scheme Orbit -configuration Debug build` succeeds. `swift test --package-path Packages/OrbitKit` passes. Launching shows the menu bar icon.

**0.2 Versioning**
- `MARKETING_VERSION` comes from the git tag (`v1.2.3` → `1.2.3`). `CURRENT_PROJECT_VERSION` = commit count `git rev-list --count HEAD` (Sparkle compares this, so it must only increase; identical for local and CI releases via `scripts/release.sh`).
- **Verify:** `scripts/build.sh 0.0.1 42` produces an app whose Info.plist shows `0.0.1` / `42`.

**0.3 CI (`.github/workflows/ci.yml`)**
- On push/PR: `macos-15` runner → `brew install xcodegen` → `xcodegen generate` → `swift test` → `xcodebuild build` (unsigned, `CODE_SIGNING_ALLOWED=NO`).
- **Verify:** a green run on the user's repo.

**0.4 Sparkle**
- Run `generate_keys` (from the Sparkle SPM artifacts) locally once. The public key goes into Info.plist `SUPublicEDKey`. The private key goes into the GitHub secret `SPARKLE_ED_PRIVATE_KEY`. **Never commit the private key.**
- Info.plist: `SUFeedURL = https://tenasia.github.io/zux-ios-origin-ecosystem/appcast.xml`, `SUEnableAutomaticChecks = YES`.
- Add `SPUStandardUpdaterController` to the app and a "Check for Updates…" menu item.
- **Verify:** the app launches, and "Check for Updates…" shows "up to date" or a feed error, not a crash.

**0.5 Release (`.github/workflows/release.yml`, trigger: tag `v*`)**
- **One‑time local setup (the user does this; document it in `docs/SIGNING.md`):** Keychain Access → Certificate Assistant → Create a Certificate… → name `Orbit Self-Signed`, type *Self Signed Root*, certificate type **Code Signing**, validity 3650 days. Export as `.p12` with a password. Add the GitHub secrets `MACOS_CERT_P12_BASE64` (`base64 -i orbit.p12 | pbcopy`) and `MACOS_CERT_PASSWORD`. Keep a backup of the `.p12`. Losing it means a new identity, so permissions get granted once more and Sparkle refuses the update (manual reinstall).
- Steps: import the cert into a temporary keychain → `xcodebuild archive` with `CODE_SIGN_IDENTITY="Orbit Self-Signed"`, `CODE_SIGN_STYLE=Manual`, `DEVELOPMENT_TEAM=""`, hardened runtime on → copy the `.app` out of the archive (no `-exportArchive`, which wants a team) → `codesign --verify --deep --strict` → `ditto` zip and `hdiutil` DMG → `sign_update` the zip (Sparkle EdDSA) → `gh release create` with the DMG and zip → regenerate `appcast.xml` (`generate_appcast`, or append an item) → push to `gh-pages`. **No notarytool/stapler.**
- Sparkle checks that the update's code signature matches the installed app's. The stable cert satisfies this. Embedded Sparkle frameworks/XPC services must be re‑signed with the same identity (`codesign --force --deep` is not enough on its own: sign nested `Sparkle.framework` binaries first, inside‑out).
- **Upgrade path:** if a Developer ID is bought later, swap the identity and add notarization. That one release changes identity (permissions are granted once more).
- **Verify:** pushing tag `v0.0.1` produces a GitHub Release with a DMG, and `appcast.xml` is reachable. Install 0.0.1, push `v0.0.2`, and "Check for Updates" installs 0.0.2.

### Phase 1: Identity, discovery, control channel

**1.1 Framing codec**: `Control/Frame.swift`: encode/decode `[u32 BE len][JSON]`, reject > 1 MiB, handle partial reads. *Tests:* round trip, split across 3 reads, oversize rejected.

**1.2 Messages**: `Control/Message.swift`: `enum Message: Codable` keyed on `t`, with unknown types decoding to `.unknown` and no throw. *Tests:* every type round‑trips, unknown is ignored.

**1.3 Identity**: `Identity/Identity.swift`: generate or load a P‑256 key (Keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), build a self‑signed cert with `swift-certificates`, expose `sha256Fingerprint`, and create `sec_identity_t` for Network.framework. Device ID = a UUID stored in UserDefaults. *Tests:* the fingerprint is stable across reloads (use an in‑memory key store in tests).

**1.4 Discovery**: `Discovery/Advertiser.swift` + `Browser.swift` on `NWListener(service:)` / `NWBrowser(for: .bonjourWithTXTRecord)`. Publish `[DiscoveredPeer]`.
- **Verify:** `dns-sd -B _orbit._tcp` lists the Mac. `orbit-sim discover` prints the Mac.

**1.5 TLS connection + pinning**: `Control/PeerConnection.swift`: NWConnection with `NWProtocolTLS.Options`, local identity, and a `sec_protocol_options_set_verify_block` that (a) accepts any cert in pairing mode, (b) otherwise compares the leaf SHA‑256 against the pinned fingerprint. Send `hello` first. Ping every 5 s.
- *Tests (loopback):* a pinned match connects. A mismatch is refused. A missing ping drops the connection within 15 s.

**1.6 Pairing**: `Pairing/PairingSession.swift`: code generation, `pair_proof` HMAC, expiry, lockout. `Pairing/PairedStore.swift`: JSON in `~/Library/Application Support/Orbit/paired.json`.
- *Tests:* correct code pairs. Wrong code fails and burns the code. A MITM simulation (different fpPeer) fails.

**1.7 `orbit-sim` basics**: subcommands `discover`, `pair --code 123456`, `connect` (stays connected and logs control messages). It keeps its own identity under `~/.orbit-sim/`.

**1.8 UI**: popover sections: **Devices** (paired: name, kind icon, online dot, unpair in context menu), **Nearby** (unpaired, "Pair" button → PairingView with QR via `CIFilter.qrCodeGenerator` + the 6‑digit code), "Check for Updates…", "Quit".
- **Phase Verify:** run the app → `orbit-sim pair --code <shown>` → the sim shows as an online paired device. Kill the sim → it goes offline within 15 s. Restart the sim → it reconnects with no pairing. Edit `paired.json` to a wrong fingerprint → the connection is refused.

### Phase 2: File sharing (Mac ⇄ device)

**2.1 Receiver**: `Files/FileReceiver.swift`: on `file_offer` from a paired peer, auto‑accept (setting, default on). Open a one‑shot TLS listener, stream to `.orbitpart` with SHA‑256 checked incrementally, then rename. Destination `~/Downloads/Orbit/` (setting). Post a UserNotification "Received X from iQOO" with a Reveal action.
- *Tests:* filename sanitizing (`../../etc/passwd`, `.hidden`, unicode, empty) and the collision suffix. A corrupted hash leaves no final file. Disk write failure → `file_done ok:false` and the partial file is removed.

**2.2 Sender**: `Files/FileSender.swift`: `send(urls:to:)` → offers → streams with progress (`Progress` per file, overall).
**2.3 UI**: a **drop zone** in the popover: drop files → device picker (or drop directly onto a device row). Also a "Send File…" button (NSOpenPanel), a progress row with cancel, and a recent transfers list (last 10, in memory). Add a Finder **Services** menu item "Send with Orbit" via `NSServices` in Info.plist. That one is cheap. The share extension is skipped for v1.
**2.4 `orbit-sim`**: `send <file>` and `receive --dir <dir>`.
- **Phase Verify:** a 1 GB file goes Mac → sim and sim → Mac with matching `shasum -a 256`. Throughput gets logged (expect >30 MB/s on loopback). A file named `../evil` lands as `evil` inside the destination folder.

### Phase 2b: Quick Drop (AirDrop-style, for our devices only)
Real AirDrop can't be used. Apple's protocol runs over AWDL plus Apple ID certificates, and Android can't speak it. Quick Drop is AirDrop's *experience* on top of the Phase 2 file stream. **No new transport.** What's added is zero‑friction send and receive.

**Behaviour**
- **From Android (Phase 8):** Share sheet → "Quick Drop" direct‑share target. Online paired devices show as shortcut targets, and one tap sends. A Quick Settings tile ("Drop to Mac") sends the last screenshot or the clipboard. Works with the app in the background via a short foreground service.
- **On the Mac:** the menu‑bar app is always running, so it's always receivable. Incoming drops show a **banner** (UserNotification with actions): `Accept` / `Decline` / `Accept & Open`. Trusted devices can be set to **auto‑accept** (per‑device setting, default on for your own devices). Files land in `~/Downloads/Orbit/` and get revealed in Finder or opened by type (images → Preview).
- **Payload kinds** (new `kind` field on `file_offer`): `file` (default), `text` (copied to the Mac clipboard, notification shows a preview), `url` (opens in the default browser on Accept). Text and URLs ride inline in the control message (≤ 64 KiB), with no file stream.
- **Batch:** one `drop_offer {did, from, items:[{fid,name,size,sha256,kind}]}` covers a multi‑select share, so you get one banner, not twenty. Progress shows as one aggregated popover row plus a menu‑bar icon badge.
- **Mac → device:** the same flow in reverse from the drop zone / Services menu, and the phone shows a heads‑up notification.

**Protocol additions (→ `docs/PROTOCOL.md`)**
| `t` | Direction | Fields |
|---|---|---|
| `drop_offer` | sender→receiver | `did, items[]` as above, `text?`, `url?` |
| `drop_accept` | receiver→sender | `did, port` (one file listener for the whole batch, files sent sequentially, each prefixed `{fid}`) |
| `drop_decline` | receiver→sender | `did` |
| `drop_done` | receiver→sender | `did, results:[{fid, ok}]` |
The single‑file `file_offer` stays for programmatic use. Quick Drop UI always uses `drop_offer`.

**Tasks**
- **2b.1** `Files/DropSession.swift`: batch state machine (offered → accepted → transferring → done/failed/declined, with a 60 s offer timeout). *Tests:* decline, timeout, partial failure reports per file, and a text/url payload over 64 KiB rejected.
- **2b.2** Notification actions (`UNNotificationCategory` with Accept/Decline/Accept & Open). Per‑device auto‑accept setting in `PairedStore`.
- **2b.3** Text → `NSPasteboard`, URL → `NSWorkspace.open` (only `http`/`https`, which is a trust boundary).
- **2b.4** `orbit-sim drop <files…> | --text "…" | --url …`.
- **Verify:** `orbit-sim drop a.jpg b.pdf c.mov` with auto‑accept off → one banner → Accept → all three land and hashes match. Decline → nothing is written. `--text` puts it on the clipboard. `--url file:///etc/passwd` is refused.

### Phase 3: Audio, device → Mac (phone/tablet music plays on Mac, mixed)

**3.1 Packet crypto**: `AudioRx/AudioPacket.swift`: header encode/decode + AES‑GCM seal/open (CryptoKit). *Tests:* round trip, tampered header fails, wrong key fails.
**3.2 Jitter buffer**: `AudioRx/JitterBuffer.swift`: a lock‑free single‑producer single‑consumer ring indexed by `ts`. Implement §3.4 rules. *Tests (deterministic, injected clock):* in‑order, reordered, 5% loss, burst late, +0.1% sender clock drift over 10 minutes keeps depth within bounds.
**3.3 Mixer**: `AudioRx/AudioMixer.swift`: one `AVAudioEngine`. One `AVAudioSourceNode` per active stream pulls from its jitter buffer (no allocation and no locks on the render thread) → `mainMixerNode` → output. Per‑stream volume and mute. Output device selection by setting `kAudioOutputUnitProperty_CurrentDevice` on `outputNode.audioUnit`. Engine restart on `AVAudioEngineConfigurationChange` (headphones plugged in).
**3.4 Session**: `audio_offer` → (if the "receive audio from <device>" toggle is on) bind UDP `NWListener`, generate key + salt, reply `audio_accept` → feed the mixer. `audio_stop` or disconnect → tear down that node.
**3.5 `orbit-sim stream <file.wav|mp3>`**: decode with AVAudioFile → 48 kHz s16 stereo → 10 ms packets on a real‑time cadence. Flags `--loss 5 --jitter 30` to simulate bad Wi‑Fi.
**3.6 UI**: each device row gets a speaker toggle, a volume slider and a level meter (RMS from a tap on the source node, updated about 15 Hz). Settings: output device picker, latency preset (Low 30 ms / Normal 60 ms / Safe 120 ms).
- **Phase Verify:** two `orbit-sim stream` instances (two identities) play two songs mixed at once on the Mac. Per‑device volume works. `--loss 5 --jitter 30` stays listenable. Plugging headphones in mid‑stream keeps playing. Log one‑way latency: sim timestamps vs playout (target <100 ms at Normal).

### Phase 4: Mac UX hardening
- Launch at login (`SMAppService.mainApp`).
- Permission onboarding screen: Local Network, Notifications, then later System Audio Recording and Screen Recording, each with a "why" line and a deep link to System Settings.
- Reconnect logic: exponential backoff 1→30 s, instant re‑resolve on Bonjour reappearance and on `NWPathMonitor` network change.
- Logging with `os.Logger` (subsystem `com.<user>.orbit`, categories per module). "Copy Diagnostics" button.
- **Verify:** toggle Wi‑Fi off/on → paired sims reconnect within 5 s with no user action. A fresh user account walks through onboarding with no dead ends.

### Phase 5: Audio, Mac → device ("share my Mac's audio")
**5.1 Capture**: `AudioTx/SystemAudioTap.swift`: Core Audio **process tap** (`CATapDescription` global stereo mixdown, `AudioHardwareCreateProcessTap`) + an aggregate device with the tap → IOProc → convert to 48 kHz s16 stereo. Info.plist `NSAudioCaptureUsageDescription`. Mode setting: **Mirror** (Mac also plays) or **Move** (tap `muteBehavior = .muted`, so only the device plays).
**5.2 Sender**: reuse `AudioPacket` and send to the device's `audio_accept` port. The Mac is now the sender side of §3.3.
**5.3 `orbit-sim listen`**: receives and plays (reuse the Phase 3 pipeline on the sim side, which is fine here since it's the receiver path, not protocol encoding).
- **Verify:** play music in Apple Music/Safari → `orbit-sim listen` on a second Mac (or the same Mac with Move mode) plays it. Move mode silences the Mac speakers. Stopping the share restores normal audio. Revoking the permission shows the onboarding hint, with no crash.

### Phase 6: Screen mirroring, device → Mac
**6.1 Decoder**: `Screen/ScreenReceiver.swift`: parse §3.6 frames → `CMVideoFormatDescriptionCreateFromH264ParameterSets` → our own hardware `VTDecompressionSession` (so Debug can read pixels back) → decoded `CVPixelBuffer`s shown through an `AVSampleBufferDisplayLayer`. On decode failure or a missing SPS/PPS, drop to the next keyframe and send `keyframe_req`. The input queue is bounded. H.264 only for now.
**6.2 Window**: `MirrorWindow`: resizable, aspect‑locked, title = device name, an always‑on‑top toggle, and FPS/latency in a debug overlay.
**6.3 `orbit-sim screen`**: sends **synthetic frames** (a moving gradient and box plus a machine-readable frame stamp: 32 blocks of frame number and 32 of a send timestamp), encoded with VTCompressionSession (H.264, real‑time, `kVTCompressionPropertyKey_MaxFrameDelayCount = 0`, no B-frames). It never captures a real screen, so there is no permission prompt and no private content on screen. That's a good stand‑in for the Android encoder.
- **Verify:** the sim's synthetic video shows in a Mac window at ≥30 fps; the Debug stamp log gives fps, dropped frames and send→decode latency (target <100 ms; the real glass‑to‑glass check waits for the Android encoder). A corrupt frame triggers `keyframe_req` and decoding resumes. Killing the sim closes the window cleanly.
- *Later, with the Android app:* touch/keyboard control from the Mac, done in Android with an AccessibilityService (`dispatchGesture`). Add a `input` control message then.

### Phase 7: Screen share, Mac → tablet
**7.1** `Screen/ScreenSender.swift`: ScreenCaptureKit (`SCStream`, display or single window picker via `SCContentSharingPicker`) → VTCompressionSession (HEVC, low latency) → §3.6 stream. Reuse the Phase 6 framing.
**7.2** **Stretch, extended display:** create a virtual display with private `CGVirtualDisplay` (no App Store, which is fine here) at the tablet's resolution, then capture *that* display. Gate it behind a "Labs" setting, since a private API can break on macOS updates.
- Open the display menu for a paired peer that advertises `screen_rx`. Choose a display or one window in the macOS picker. The outgoing codec is HEVC by default and can be switched to H.264 in Settings.
- The Labs switch exposes extended display sharing for tablets. Enter the tablet width and height in pixels. The virtual display exists for that share.
- **Verify:** pair a simulator against Debug Orbit with a temporary data directory, then run `orbit-sim screen-view` with that simulator's identity. Share a display and then a single test window. For synthetic transport verification, launch Debug Orbit with `--data-dir=<temp>` and `--share-test-pattern-to=<sim device id>`, and run `orbit-sim screen-view --headless --seconds 6`.

### Phase 8: Android app (separate plan later; notes so the Mac side is ready)
- One Kotlin + Jetpack Compose app for both devices. `NsdManager` for discovery. Ktor or plain `SSLSocket` for TLS with a pinned `X509TrustManager`.
- **Audio out:** `MediaProjection` + `AudioPlaybackCaptureConfiguration` (USAGE_MEDIA/GAME/UNKNOWN) in a `foregroundServiceType="mediaProjection"` service. **Limits to tell the user:** Android 14+ asks for screen‑capture consent *every session*. Apps that opt out (some DRM streaming apps) can't be captured. The phone may still play locally, so test whether muting the phone affects the captured audio.
- **OriginOS / ZUXOS kill background apps aggressively.** Onboarding needs: battery optimization exemption, "Autostart" permission, a pinned recents card, and a persistent notification.
- File share target: Android share sheet → "Orbit" → pick device.
- The Android app is built against `docs/PROTOCOL.md` and tested against the real Mac app (and `orbit-sim` running on the Mac).
- **Dev setup (already done):** both devices have Wireless debugging paired with the Mac. `brew` adb is at `/opt/homebrew/bin/adb`.
  | Device | Model | LAN IP | adb (last seen 2026‑11‑29) |
  |---|---|---|---|
  | Tablet | TB710FU | 192.168.1.7 | `adb connect 192.168.1.7:33355` |
  | Phone | V2352A | 192.168.1.6 | `adb connect 192.168.1.6:42353` |
  The wireless‑debugging **port changes** whenever Wireless debugging restarts. If `adb connect` fails, read the new port from Developer options → Wireless debugging, or run `adb mdns services`. Install builds with `adb -s <ip:port> install -r app-debug.apk`.
- **Target SDK 36 (Android 16)** on both devices. `minSdk 29` (AudioPlaybackCapture needs 29+).

---

## 5. Risks to watch

| Risk | Mitigation |
|---|---|
| Router **client isolation** / guest Wi‑Fi blocks peer traffic | Detect "discovered but can't connect" and show a hint. Use the main SSID, 5/6 GHz. |
| macOS **Local Network** prompt denied → silent failure | Onboarding check + a deep link. Bonjour browse errors bubble up to the UI. |
| Self‑signed cert lost or rotated → new identity | Back up the `.p12`. Never regenerate it casually. |
| First launch blocked by Gatekeeper (no notarization) | README install note: right‑click → Open, or the `xattr` command. |
| Clock drift → buffer creep | §3.4 drop rule + the drift test in 3.2. |
| Render‑thread stalls (locks/allocations) | SPSC ring and preallocated buffers. Profile with Instruments "Audio System Trace" once. |
| Private `CGVirtualDisplay` breaks | Labs flag only. Mirror mode never depends on it. |

---

## 6. Instructions for the implementer (Sonnet)
1. Work phase by phase and task by task. Don't start a task until the previous Verify passed. If a Verify can't pass, stop and report. Don't weaken the check.
2. TDD for everything in OrbitKit. UI gets manual Verify steps.
3. Keep logic out of the app target. Views only read `AppModel`.
4. No new dependencies beyond Sparkle, swift-certificates and swift-crypto without asking.
5. Never commit secrets (Sparkle private key, certificates, ASC keys). They live only in GitHub Secrets.
6. Commit per task (`feat(audio-rx): jitter buffer with drift handling`). Tag a release (`vX.Y.0`) at the end of each phase so the update pipeline gets exercised continuously.
7. Any protocol change updates `docs/PROTOCOL.md` in the same commit.
