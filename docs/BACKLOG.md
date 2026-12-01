# Backlog: untested, unbuilt, and known shortcuts (Mac Phases 0–6)

Collected 2026-11-29 after Mac v0.6.0. Everything so far was verified only against `orbit-sim` on the same Mac. Most items get caught once the Android app pairs for real, so they're grouped by **the Android phase that first makes them testable**. Each Android phase's Verify should tick off its section here (`- [x]` plus a short note and date). Items that turn into bugs become tasks in that phase or a Mac fix.

Legend: **[T]** untested, **[U]** not built, **[S]** known shortcut/limit, **[A]** user action.

## Now: no Android needed (UI walkthrough on the installed Orbit)
- [ ] [T] Menu bar panel: Devices/Nearby, the Pair window (QR + code), Unpair in the context menu (Phase 1)
- [ ] [T] Settings window opens from the menu bar (SettingsLink in an LSUIElement app) (Phase 3)
- [ ] [T] Setup window: Local Network, Notifications, System Audio Recording rows, the Launch at login checkbox (Phases 4–5)
- [ ] [T] Launch at login on the installed app: `.enabled` / `.requiresApproval` states (Phase 4)
- [ ] [T] Notifications allowed for the installed app (the Debug build showed "Denied") (Phase 2)
- [ ] [T] Copy Diagnostics from Settings (Phase 4)
- [ ] [T] Mirror/Move picker and output device + latency pickers in Settings (Phases 3, 5)
- [ ] [A] Back up `~/.orbit-signing/orbit.p12` and its password, plus the Sparkle private key (`generate_keys -x`), somewhere off this Mac (Phase 0)
- [ ] [T] In-app update beyond 0.1.0. Next confirm: the installed app reaches the latest version via Check for Updates (Phase 0)

## A2: real pairing and connection (phone, then tablet)
- [x] [T] Pairing a real device by QR, including the QR `fp` check against the TLS cert (Phase 1). Phone paired by QR (A2)
- [x] [T] Mac accepts an Android Keystore certificate (no EKU), the first interop risk (Android plan A2.1). Accepted first try (A2)
- [~] [T] Discovery of real devices in Nearby. Works phone↔Mac (A2). Unit tests for Advertiser/Browser still missing (Phase 1)
- [~] [T] Nearby row opens pairing for the selected device ID and certificate fingerprint prefix (2026-12-01). Real discovery and selection walkthrough pending.
- [ ] [T] Real Wi-Fi off/on: device reconnects, and the Mac listener restarts on a path change (Phase 4)
- [ ] [T] Mac listener `.failed` → backoff restart branch (Phase 4)
- [ ] [T] Local Network "denied" detection/status in the real world (Phase 4)
- [ ] [T] Online/offline dot and the ~15 s offline detection with a sleeping phone (Phase 1)
- [x] [T] Mac accepts a new pairing proof from a known fingerprint while the pairing window is open. Verified by pairing twice with the same simulator identity against the Debug app (2026-12-01).
- [ ] [T] Phone: wrong-QR rejection live (QR pairing itself works, A2)
- [ ] [T] Phone: 15 s silence timeout with a real network drop or sleeping phone; screen off 10 min stays connected (A2.4)
- [ ] [T] Tablet: A2 verify (pair, reconnect, screen-off) once wireless adb is back (A2)
- [ ] [S] Phone now runs a debug-signed build; reinstall the release APK before testing the in-app updater (A2)

## A3: files and Quick Drop
- [ ] [T] Accept / Decline / Accept & Open banner for an incoming drop, and "Reveal in Finder" on Received (Phase 2)
- [ ] [T] Popover drop zone, drop onto a device row, device picker, Send File…, progress + cancel, recents (Phase 2)
- [ ] [T] Finder → Services → "Send with Orbit" (Phase 2)
- [ ] [T] Throughput over real Wi-Fi, both directions (only loopback measured) (Phase 2)
- [~] [T] The menu-bar icon shows file transfer activity (Phase 2). Visual walkthrough pending (2026-12-01).
- [~] [T] Settings changes or resets the download folder (`orbit.destination`, default `~/Downloads/Orbit`). Picker and Finder walkthrough pending (2026-12-01).

## A4: audio, device → Mac
- [ ] [T] Real Wi-Fi audio quality and latency (loopback: ~59 ms buffer, ~72 ms est. total) (Phase 3)
- [ ] [T] UDP source address equals the control-connection address over Wi-Fi / multiple interfaces (Phase 3)
- [ ] [T] Two real devices mixed at once, per-device volume and the level meter in the UI (Phase 3)
- [ ] [T] Headphones plugged or unplugged mid-stream (Phase 3)
- [ ] [S] Packet loss is concealed with silence, so it clicks. Consider repeat-last-frame fade or Opus (Phase 3)
- [ ] [S] Output device: after choosing one, then "System default", it stays pinned to the old default (Phase 3)
- [ ] [S] 32-bit `ts` wraps after ~24.8 h of continuous streaming. Not handled (Phase 3)
- [ ] [S] One startup underrun raises the adaptive target 60 → 70 ms (Phase 3)

## A5: audio, Mac → device
- [ ] [T] Global tap (all Mac audio except Orbit) with real use. Never tested, by design (privacy) (Phase 5)
- [ ] [T] Mirror mode audibly (Mac and device both play) (Phase 5)
- [ ] [T] No echo when the same device both sends to and receives from the Mac (bundle-ID exclusion, macOS 26+) (Phase 5)
- [ ] [S] macOS 15–25 fallback (restart tap when Orbit's process object appears) is untested. Only matters on older macOS (Phase 5)
- [ ] [S] System Audio Recording status is inferred from the last tap attempt (Phase 5)
- [ ] [S] Tap clock is the default output device. Mid-stream failure is detected only via the aggregate's alive listener (Phase 5)

## A6: screen, device → Mac
- [ ] [T] Real Android MediaCodec H.264: config frames, keyframe cadence, static-screen behavior (no idle timeout on the Mac) (Phase 6)
- [ ] [T] Glass-to-glass latency on Wi-Fi (loopback: median ~14 ms send→decode) (Phase 6)
- [ ] [T] Rotation / size change mid-session: does MirrorWindow handle a new offer or SPS and aspect? File a Mac fix if not (Phase 6)
- [x] [T] Mac encoder and decoder handle HEVC. Covered by the pinned TLS round-trip test and the Debug-to-simulator synthetic stream (2026-12-01).
- [~] [T] Settings includes a per-device Accept Screen toggle. UI walkthrough pending (2026-12-01).

## A7 and later
- [x] [T] Mac-to-simulator screen transport. Debug Orbit sent 120 HEVC synthetic frames and `orbit-sim screen-view` decoded all 120 (2026-12-01).
- [ ] [T] Phase 7 system picker with a real display and with a single test window. Confirm the receiver sees the selected source and stop sharing from each end.
- [ ] [T] Phase 7 Labs extended display. Confirm creation, dimensions, capture, and teardown on this macOS version.
- [ ] [U] Android A7 fullscreen receiver and tablet verification.
- [ ] [U] Touch/keyboard control of the device from the Mac
- [ ] [U] NFC "tap to share" sticker (discussed 2026-11-29, parked)
- [ ] [A] GitHub Actions: CI and `release.yml` never ran (billing lock). When unlocked: add secrets `MACOS_CERT_P12_BASE64`, `MACOS_CERT_PASSWORD`, `SPARKLE_ED_PRIVATE_KEY`, then run CI once (Phase 0)
- [ ] [S] Mac identity key is protected by file permissions only (`identity.p12`, 0600), not the Keychain. Revisit if Orbit ever gets a Team ID (Phase 1)
- [ ] [S] No notarization, so the first install needs right-click → Open (Phase 0)
