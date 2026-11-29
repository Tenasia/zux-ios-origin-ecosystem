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
| `drop_offer` | sender→receiver | `did, items:[{fid,name,size,sha256,kind}], text?, url?` | Quick Drop: one offer per batch (see §3.1) |
| `drop_accept` | receiver→sender | `did, port` | `port` is the receiver's one file listener for the whole batch (0 when there are no files) |
| `drop_decline` | receiver→sender | `did` | Declined, timed out, invalid or from an unpaired device |
| `drop_done` | receiver→sender | `did, results:[{fid, ok}]` | After every file was checked (`[]` for a text/link-only drop) |
| `screen_offer` | sender→receiver | `sid, codec:"h264"|"hevc", w, h, fps` | |
| `screen_accept` | receiver→sender | `sid, port` | |
| `screen_stop` | either | `sid` | |
| `unpair` | either | — | |
| `error` | either | `code, msg` | |

Unknown `t` values are ignored, not fatal, so the protocol can grow.

### 3.1 Quick Drop (`drop_*`)
AirDrop-style send for paired devices, on top of the file stream (§5). One `drop_offer` covers a whole multi-select share, so the person sees **one** prompt per batch.
- `items[]` are files (`kind` is `"file"`, reserved for later kinds; a receiver rejects any other value). Their `fid`s identify them in the stream and in `drop_done`. A drop may carry no files at all.
- `text` and `url` ride inline in the offer, at most 64 KiB each (UTF-8 bytes): no stream. `text` goes to the receiver's clipboard once accepted. `url` must be `http` or `https` with a host; anything else (`file:`, `javascript:`, …) makes the receiver refuse the whole offer (`error {code:"bad_offer"}`, then `drop_decline`). A link is opened only after the person accepted it explicitly, never by auto-accept.
- The receiver answers within 60 s (person or auto-accept policy). No answer means `drop_decline`.
- On `drop_accept` with files, the sender connects to `port` and sends the files **sequentially**, each prefixed with `{fid}` as in §5, in `items` order. The receiver replies `drop_done` with one result per file; a bad file does not fail the others.
- Receivers reject offers from unpaired devices. Per-device auto-accept (default on) is receiver-side policy, not protocol.
- `file_offer` stays for programmatic single-file sends; it is always a plain file.

## 4 Audio packets (UDP)
```
plaintext header (12 B): magic "OA"(2) | ver=1(1) | flags(1) | seq u32 BE | ts u32 BE (sample index)
ciphertext: AES‑256‑GCM(key, nonce = salt(4) ‖ 0x00000000 ‖ seq(4) ... 12 B total, aad = header) of PCM payload (10 ms = 480 frames × 2 ch × 2 B = 1920 B)
tag (16 B)
```
- The receiver drops packets with a bad tag, or with `seq` older than the playout point.
- **Jitter buffer:** target 40 ms, adaptive 20 to 120 ms. Underrun means play silence. If depth stays above target + 30 ms for 1 s (clock drift), drop one 10 ms frame. `shortcut:` frame drop/insert instead of resampling, so expect a rare click. Upgrade to a tiny resampler if audible.

## 5 File stream
The **receiver** opens a one-shot TLS listener on port 0 and returns the port in `file_accept` (or `drop_accept`); the **sender** connects to it. That works in both directions (Mac to phone and phone to Mac). The stream uses the same identities as the control channel and is mutually pinned: the listener accepts only the offering device's pinned certificate, the sender only the receiver's.

Per file, in offer order: `[u32 BE len][JSON {"fid": …}]` then exactly `size` raw bytes. A batch sends its files back to back on the one connection. The sender closes the stream after the last byte, but only after the receiver confirmed over the control channel (`file_done` / `drop_done`), because closing earlier can discard bytes the receiver has not read yet.

- The receiver writes to a hidden `.<uuid>.orbitpart` file next to the destination, computes SHA-256 incrementally, and accepts a file only if the byte count equals `size` **exactly** and the hash matches `sha256` (lowercase hex). It then renames atomically (never overwriting) and sends `file_done {ok:true}`. Any failure deletes the partial and sends `ok:false`. A hash mismatch fails only that file. Any other stream failure fails that file and the rest of the batch.
- A sender that keeps sending after the last announced byte is rejected (the last file fails). Cancelling on either side closes the stream; the receiver then deletes its partial.
- The listener closes after one connection, or after 60 s with no connection or no data.
- **Names are a trust boundary.** Receivers keep only the last path component (split on `/` and `\`), drop control characters and bidi overrides, strip leading dots and surrounding spaces, cap the name at 255 UTF-8 bytes (keeping a short extension), and use `file` if nothing is left. Name clashes get ` (1)`, ` (2)` before the extension. The final path must stay inside the destination folder.
- Offers from devices that are not paired are answered with `file_reject {reason:"not_paired"}`. Unanswered offers time out after 60 s.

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

**file_offer**

```
json:  {"fid":"11111111-1111-1111-1111-111111111111","name":"photo.jpg","sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","size":12345,"t":"file_offer"}
frame: 000000ab7b22666964223a2231313131313131312d313131312d313131312d313131312d313131313131313131313131222c226e616d65223a2270686f746f2e6a7067222c22736861323536223a2265336230633434323938666331633134396166626634633839393666623932343237616534316534363439623933346361343935393931623738353262383535222c2273697a65223a31323334352c2274223a2266696c655f6f66666572227d
```

**drop_offer**

```
json:  {"did":"22222222-2222-2222-2222-222222222222","items":[{"fid":"11111111-1111-1111-1111-111111111111","kind":"file","name":"photo.jpg","sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","size":12345},{"fid":"33333333-3333-3333-3333-333333333333","kind":"file","name":"notes.pdf","sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","size":0}],"t":"drop_offer","text":"hello orbit"}
frame: 000001ac7b22646964223a2232323232323232322d323232322d323232322d323232322d323232323232323232323232222c226974656d73223a5b7b22666964223a2231313131313131312d313131312d313131312d313131312d313131313131313131313131222c226b696e64223a2266696c65222c226e616d65223a2270686f746f2e6a7067222c22736861323536223a2265336230633434323938666331633134396166626634633839393666623932343237616534316534363439623933346361343935393931623738353262383535222c2273697a65223a31323334357d2c7b22666964223a2233333333333333332d333333332d333333332d333333332d333333333333333333333333222c226b696e64223a2266696c65222c226e616d65223a226e6f7465732e706466222c22736861323536223a2265336230633434323938666331633134396166626634633839393666623932343237616534316534363439623933346361343935393931623738353262383535222c2273697a65223a307d5d2c2274223a2264726f705f6f66666572222c2274657874223a2268656c6c6f206f72626974227d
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
