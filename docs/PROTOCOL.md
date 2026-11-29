# Orbit wire protocol v1

Source of truth for every Orbit implementation (the Mac app, `orbit-sim`, and the future Kotlin app). Any protocol change updates this file in the same commit.

## 1 Discovery
- Bonjour service `_orbit._tcp`, TXT record: `id=<deviceId UUID>`, `name=<display name>`, `kind=mac|phone|tablet`, `v=1`, `fp=<first 16 hex chars of cert SHA‑256>`.
- Every device advertises *and* browses. The Mac's control port comes from the OS (port 0).
- Info.plist needs: `NSLocalNetworkUsageDescription`, `NSBonjourServices = [_orbit._tcp]`.

## 2 Identity and pairing
- Each device has a long‑term P‑256 key and a self‑signed cert (Mac: key in Keychain, cert built with `swift-certificates`; Android: AndroidKeyStore + BouncyCastle later).
- **Pairing (one time per device):**
  1. The Mac shows a QR code `orbit://pair?id=…&host=…&port=…&fp=<full cert sha256>&code=<6 digits>` plus the 6‑digit code as text.
  2. The peer connects over TLS and accepts any cert for this connection only. It checks the Mac's cert fingerprint against the `fp` from the QR (when scanned).
  3. Both sides send `pair_proof = HMAC‑SHA256(key=code, msg="orbit-pair-v1" ‖ fpMac ‖ fpPeer)`. A match on both sides means no man in the middle (channel binding).
  4. Both store `{deviceId, name, kind, certFingerprint}`. From then on, TLS verification **pins** that fingerprint and rejects anything else.
- The code expires after 2 minutes or one failed attempt. Lock out after 5 failures per minute.
- Unpair = delete the record on that side. The other side gets `unpair` if it's online.

## 3 Control channel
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

## 4 Audio packets (UDP)
```
plaintext header (12 B): magic "OA"(2) | ver=1(1) | flags(1) | seq u32 BE | ts u32 BE (sample index)
ciphertext: AES‑256‑GCM(key, nonce = salt(4) ‖ 0x00000000 ‖ seq(4) ... 12 B total, aad = header) of PCM payload (10 ms = 480 frames × 2 ch × 2 B = 1920 B)
tag (16 B)
```
- The receiver drops packets with a bad tag, or with `seq` older than the playout point.
- **Jitter buffer:** target 40 ms, adaptive 20 to 120 ms. Underrun means play silence. If depth stays above target + 30 ms for 1 s (clock drift), drop one 10 ms frame. `shortcut:` frame drop/insert instead of resampling, so expect a rare click. Upgrade to a tiny resampler if audible.

## 5 File stream
On `file_accept`, the sender opens a new TLS connection to `port` (same pinned cert), writes `[u32 len][JSON {fid}]`, then exactly `size` raw bytes, then closes. The receiver writes to `<name>.orbitpart`, checks the SHA‑256, renames, then sends `file_done`. On a name clash, append ` (1)`, ` (2)`… and never overwrite. Sanitize `name` (strip `/`, `..`, leading dots, control chars), because it's a trust boundary.

## 6 Screen stream
New TLS connection to `port`: frames of `[u32 len][u8 type: 0=config(SPS/PPS/VPS),1=keyframe,2=frame][u64 pts_us][payload Annex‑B]`. The receiver can send `{"t":"keyframe_req"}` on the control channel after a decode error.

## Implementation notes (settled in Phase 1)

- **Who connects.** In v1 the phone/tablet opens the control connection to the Mac (the Mac only listens), so there is one connection per paired device. Both sides still advertise and browse.
- **TLS.** TLS 1.3 minimum, **mutual** authentication: the listener requests a client certificate, so both sides pin. Certificates are self-signed P-256 (ECDSA with SHA-256) with extended key usage serverAuth and clientAuth. The fingerprint is the SHA-256 of the DER certificate; `fp` in the QR is its 64-char lowercase hex, `fp` in the TXT record is the first 16 chars.
- **Verification.** In pairing mode accept any certificate. Otherwise accept only a certificate whose fingerprint equals a paired device's pinned fingerprint. A paired Mac accepts a certificate it does not know only while a pairing code is active.
- **Hello.** Each side sends `hello` as the first frame after the TLS handshake. The Mac treats a connection as an already-paired device only if the `hello` `id` matches a paired record **and** the certificate fingerprint matches that record.
- **Pairing handshake.** The peer (initiator) sends `hello`, then `pair_proof`. The Mac checks the proof (channel binding uses the fingerprints each side observed in TLS: `fpMac` is the Mac's certificate, `fpPeer` is the peer's). If it matches, the Mac stores the peer and replies with its own `pair_proof` (same HMAC value), which the peer verifies before storing the Mac. On any failure the Mac sends `error` and closes. A code is consumed by the first proof attempt, right or wrong. An unauthenticated connection is dropped after 10 s.
- **Ping.** Every 5 s each side sends `ping {ts: unix ms}`; the other answers `pong` with the same `ts`. Any received frame counts as liveness. 15 s (3 intervals) of silence closes the connection. `ping`/`pong` and unknown types never reach application logic.
- **Malformed frames.** A frame whose JSON cannot be decoded is ignored. A length above 1 MiB closes the connection.
- **JSON.** Decoders must accept any key order and ignore unknown keys. The reference encoder sorts keys (used by the vectors below).

## Test vectors

Frames are hex of `[u32 BE length][UTF-8 JSON]`.

**hello**

```
json:  {"caps":["audio_tx","file"],"id":"00000000-0000-0000-0000-000000000001","kind":"phone","name":"Sim","t":"hello","v":1}
frame: 000000767b2263617073223a5b22617564696f5f7478222c2266696c65225d2c226964223a2230303030303030302d303030302d303030302d303030302d303030303030303030303031222c226b696e64223a2270686f6e65222c226e616d65223a2253696d222c2274223a2268656c6c6f222c2276223a317d
```

**ping**

```
json:  {"t":"ping","ts":1700000000000}
frame: 0000001f7b2274223a2270696e67222c227473223a313730303030303030303030307d
```

**pair_proof**

```
json:  {"mac":"7e071c72064c4efa48476aaad3ef2139e1fa67486181e0ae9c4015ffa6d40d6d","t":"pair_proof"}
frame: 0000005b7b226d6163223a2237653037316337323036346334656661343834373661616164336566323133396531666136373438363138316530616539633430313566666136643430643664222c2274223a22706169725f70726f6f66227d
```

**Pairing HMAC**

```
code   = "123456"                      (UTF-8 bytes are the HMAC key)
fpMac  = 000102...1e1f                 (32 bytes: 0x00 to 0x1f)
fpPeer = 202122...3e3f                 (32 bytes: 0x20 to 0x3f)
msg    = "orbit-pair-v1" || fpMac || fpPeer
mac    = HMAC-SHA256(key, msg) = 7e071c72064c4efa48476aaad3ef2139e1fa67486181e0ae9c4015ffa6d40d6d
```

These vectors are asserted (encode and decode) in `Packages/OrbitKit/Tests/OrbitKitTests/GoldenVectorTests.swift`.
