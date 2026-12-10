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
| `hello` | both | `id, name, kind, v, caps:[audio_tx,audio_rx,file,screen_tx,screen_rx], model?` | First frame after TLS. The Mac can include its hardware model identifier for the companion UI. |
| `pair_proof` | both | `mac` (hex) | Pairing only |
| `ping` / `pong` | both | `ts` | Every 5 s. 3 missed means disconnected |
| `audio_offer` | sender→receiver | `sid, rate:48000, ch:2, fmt:"s16le", frame_ms:10` | Wants to stream audio. Either side can be the sender (see §3.0 below) |
| `audio_accept` | receiver→sender | `sid, udp_port, key` (base64 32B), `salt` (base64 4B) | Receiver picks port, key and salt, whichever side it is |
| `audio_stop` | either | `sid` | Ends the stream. As a reply to `audio_offer` it means refused (receiver toggle off, bad offer) |
| `file_offer` | sender→receiver | `fid, name, size, sha256` | One per file |
| `file_accept` / `file_reject` | receiver→sender | `fid, port` / `fid, reason` | Auto‑accept from paired devices (setting) |
| `file_done` | receiver→sender | `fid, ok` | After hash check |
| `drop_offer` | sender→receiver | `did, items:[{fid,name,size,sha256,kind}], text?, url?` | Quick Drop: one offer per batch (see §3.1) |
| `drop_accept` | receiver→sender | `did, port` | `port` is the receiver's one file listener for the whole batch (0 when there are no files) |
| `drop_decline` | receiver→sender | `did` | Declined, timed out, invalid or from an unpaired device |
| `drop_done` | receiver→sender | `did, results:[{fid, ok}]` | After every file was checked (`[]` for a text/link-only drop) |
| `screen_offer` | sender→receiver | `sid, codec:"h264"|"hevc", w, h, fps` | The Mac only accepts `h264` for now, up to 4096 x 4096 and 120 fps |
| `screen_accept` | receiver→sender | `sid, port` | `port` is a one-shot pinned TLS listener (§6) |
| `screen_stop` | either | `sid` | Ends the stream. As a reply to `screen_offer` it means refused (unpaired, "accept screen" off, bad offer) |
| `keyframe_req` | receiver→sender | `sid` | After a decode error or a dropped frame: send a keyframe (with SPS/PPS) as soon as possible |
| `unpair` | either | — | |
| `error` | either | `code, msg` | |

Unknown `t` values are ignored, not fatal, so the protocol can grow.

### 3.0 Audio direction and capabilities
Audio flows both ways over the same three messages. The **sender** (whoever has the audio) sends `audio_offer`; the **receiver** answers `audio_accept` with its own UDP port, key and salt (or `audio_stop` to refuse); the sender then streams §4 packets to the UDP port at the host address of the receiver's control connection. Either side ends it with `audio_stop {sid}`, and a control disconnect ends it too.
- **Device to Mac:** the device offers; the Mac accepts if "receive audio from this device" is on.
- **Mac to device:** the Mac offers. The Mac only offers to a device whose `hello` caps contain `audio_rx`, and only when the person turned "Send Mac audio" on for it. A device that cannot play audio must leave `audio_rx` out. It answers with `audio_accept` or `audio_stop` (refused), and may send `audio_stop {sid}` at any time to end the stream.
- `audio_tx` in caps means the device can send audio; `audio_rx` means it can receive it. The Mac advertises `audio_rx` (and `file`). One stream per direction per device at a time; a new offer replaces the old stream of the same direction.
- `sid`s are chosen by the offering side. Each side routes `audio_stop` by `sid`, so a stop for the other direction's stream is ignored.
- A device receiving the Mac's audio accepts datagrams only from the Mac's address (the host of its control connection), as §4 says for the Mac.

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
- Exactly 1948 bytes per datagram. The receiver drops anything with a wrong length, magic or version, a bad tag, or a `ts` that is not a multiple of 480, and any packet whose `ts` is older than the playout point. `ts` is the index of the packet's first sample; it advances by 480 per packet, and the receiver slots packets by `ts`, not by arrival order. `seq` only feeds the nonce (a fresh key per session, so a nonce is never reused).
- The receiver accepts datagrams only from the host address of the sender's control connection and tears the stream down on `audio_stop`, on control disconnect, or after 5 s without a valid packet. The key and salt travel only inside the TLS control channel.
- **Jitter buffer:** target 40 ms, adaptive 20 to 120 ms. Underrun means play silence. If depth stays above target + 30 ms for 1 s (clock drift), drop one 10 ms frame. `shortcut:` frame drop/insert instead of resampling, so expect a rare click. Upgrade to a tiny resampler if audible.

### 4.1 Audio vectors
The sealed packet is asserted (seal and open) in `Packages/OrbitKit/Tests/OrbitKitTests/AudioPacketTests.swift`; it was generated independently with Node's OpenSSL AES-256-GCM.
```
key     = 000102...1e1f   (32 bytes: 0x00 to 0x1f)
salt    = a1b2c3d4
seq     = 7, ts = 3360, flags = 0
payload = 1920 bytes, byte i = i & 0xff
nonce   = a1b2c3d4 00000000 00000007
header  = 4f4101000000000700000d20
tag     = 2910982b2ad863b0ef870948f92c71d5
packet  = header ‖ ciphertext(1920 B) ‖ tag   (1948 B)
4f4101000000000700000d20cedf98a27cff6c4a01e4b80e0366879174ec2ccf4ee380041707c340a94e62f55f58fd3286b6151ff56495d9d028c6ccc8ffdbc90ede1ef3b3dc82f0feea68ecbfebc9e0aad07318bb6fc6ea0b67288efb72767b0742a776348f6872e124c92106ae415255583b3c3a745582f3be0b2fc823534a08e163629fb9abe0597e73a8873fcb907a97a2d3c589c2ac4323d1034f2b788d62fc168fa5934cf158f88f640bf4a062344af916a25e0371d52fa7876652561badde404b46f6ada6238ab2cf23e0659ce4c25b3225aefaba9a19c01ba0e71d096884007873afd6dedbc288864849a21be015ef6a72cc1547438f8fd092e35108abbad2d56fc724921fe3982c9681e9de00c79f59eef8a02bf16f1c3eac04dc6d3e7df19d77d25a80559b5c1533fb7be20689c817f3c8e626f67e78905877ddbc46b520a817ebece4863767c045ec1880b03e5dc2f01047e0a321a5ff100f0e1b5b60d148601dcef37c3d87cf60c9ee910c3503111385fbd8a700a18a1527a75f2544b8fd49102e0f9d95630d80022af4c18ff90810373d07ae86e6894706759e89d3f53ea06c7e657803f19ed4d8cf607681e2336c4a268a96e707ae818022cc94dc8dcb403bd5b98ec4a902b36dea06a30c2b140361c201c4284623b252d2fcdec176afd9aee10c9dd50b9817f3133cbe69d537aa1e410aa36f6ef35d47246c2fbb81762fc4bb38afa279cdfdae5534467540ea561b53ab4e6925cfee5d8fdb7b8fe76942fa0ff2e48d352290fa087d1958ce9a3a36d08f5933b0f1c467fa26520d2355056adadb754a5e376c0fca41abee23ddca9d4c0c67653a58bffb75e101f8fff9cd754144223bfc47f92ad307d59173b7cf805e06f8c519f5cbb7aca484057884555e6e2ee9871aadb62694143969560c848d8f7da746e866023204b1e163771195f8aa4625d8ccfdcbf4eeba952c6eb21a5091f8a2c551826cdc010856b2813643a15738f2edaf16d61de0030e844d6475509f302ab9c7b0c8371ff270e9309943608d830882fec2fddbb45c067e64909c7f0e72ca6b030ba54419fd2a5da68bedef760d9384ea1e7618148ab83c8a5f6720de29be91a08378e2d035ab8ac7bd1d6c8328664b47a25d4f2272cb2cf3328b7ac2f47c31d8df0bced885a8294b52a4d3d0c4b272c3e2f34429d543bdc90cd461bb1795119d96608c1df89578b07ef84ec0a0ac4763cb09bd7d3e21c716d219f5f857e715acc5435e775fa9de740656d4fbd1251ab1a0d8a3d5a3597b1626959defb4cebcc04d11fcbd7fd84fee4de19844fe60bfddfcb93ee8a318f21fc450ff30136966f4011999ab7ff5c2a7703d8656f195b628bfbde30d4dbbf9085264b645b8967fd133c17ea668da3c963e9291a29ddaf27efb2e3851c747170125c836244893cc3b71407cdffd2e093c48681095fbd791413d777a7aa846f11acb0979f0ae12f4b69bd633f70e9dbe50ed2ab56e14baf867e431270a3f13c78f9cd47acdc4a0edf4a41b11495e7751d7580a865968953f18b34382c30c93a41a319777e8cf309f8864e785663cca5867974aaab807dc2f3f947921f474b6964b8f1f5e5b614a8ac0b619e1cc0f83dc8241de7d1d749418c95a48675faab14d5cee9c5d02eb276f56cddd114d77042bc3bb2d321102132d1ab14a5b6caf5529bad32f9e2bc7c9f6a2c47c3f22ef98a05ae69135d5887ce62ce517d4bf41a4c58578edc1533c67970bab42383279e3e9e00c1854c98cecede044a79a63ff93f9bce64ef009cdf2b9d74a37a34b808c1d5765934e44fb034bda5a07df021e14c3c282fb0197d8c91c30f807a3dd101aad2d0f52093234bf64e6e34b747988c14dac9b354058162a90b3fc9faf15aad301728198d033903308712a68428fa8c1d635c01be590f205901c015f5dc125f23549e0ce3f4ea4a4a5d8bb29f75bbb399f85d2e01242dda5327cc0005ba48d717d444e0a936f8558a1114a3254a8856bfa61d6ecffd303e5adc677b20bf4397e5b600e2bcaaa03a5b63a81f5d3fce6a3c789f55d6a607506b4dfae17f0b8a6347f703b083a53aa6d5c39f76cb24221771a96a925d7426df0a43ba2444d80f2c1f7c72d7e6ed8ab5f6f6915b0074099464d820629194bbe03c1890ed64a67c8bbb66fe41e5dcbe0ed51b86e4b8a3f6e31a4ed4a92fe8aa30f2b56d237c0e118065fa91506b54d955b7413034d6880c64c476a8befa5c27441a7c9adf5261364dcb9b89fb616acd26ad939d270417d688b037ee0283ab6f4f6ff32b71ec1493681e44f2fed55dbaa22677fb7987d678aa39f99b4c96594e2da8db350e89ab834bcf032cddc2c7659ed05cd42d0aece5d6c7005011656f42d23c5854114e06bc2f4200158a9fabee27488b970cf6ccf935d6d4b88b1b1d55070874243830b7889bfd075c4c3ec78debd1a41fa555c02c36700757b4615065c712e8ec481a9cc5365872df24a83b66231c4e02dab09366d9db0c45324eeab1857ee1363654d660603595e7d85fbb3c3e8bb9248e0560b5ae3b6237a0f2bff8b4b4e23b2deca20b89aedd90c90acf342c08c90b4273ec5c333262a959a2e7004e0ec0deac580d2015c083100da5250bb7fba2a6e1ceb212ab7655217a92e25a457b685bb11e56b982de091ab844da74bcc783f150159bd7183ae95a1bdf75e3365fb27f083a03a73520d9eae170c4397c3f563a22910982b2ad863b0ef870948f92c71d5
```

**audio_offer**

```
json:  {"ch":2,"fmt":"s16le","frame_ms":10,"rate":48000,"sid":"44444444-4444-4444-4444-444444444444","t":"audio_offer"}
frame: 000000707b226368223a322c22666d74223a227331366c65222c226672616d655f6d73223a31302c2272617465223a34383030302c22736964223a2234343434343434342d343434342d343434342d343434342d343434343434343434343434222c2274223a22617564696f5f6f66666572227d
```

**audio_accept** (the same key and salt as above, base64)

```
json:  {"key":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=","salt":"obLD1A==","sid":"44444444-4444-4444-4444-444444444444","t":"audio_accept","udp_port":50000}
frame: 000000997b226b6579223a2241414543417751464267634943516f4c4441304f4478415245684d554652595847426b61477877644868383d222c2273616c74223a226f624c4431413d3d222c22736964223a2234343434343434342d343434342d343434342d343434342d343434343434343434343434222c2274223a22617564696f5f616363657074222c227564705f706f7274223a35303030307d
```

## 5 File stream
The **receiver** opens a one-shot TLS listener on port 0 and returns the port in `file_accept` (or `drop_accept`); the **sender** connects to it. That works in both directions (Mac to phone and phone to Mac). The stream uses the same identities as the control channel and is mutually pinned: the listener accepts only the offering device's pinned certificate, the sender only the receiver's.

Per file, in offer order: `[u32 BE len][JSON {"fid": …}]` then exactly `size` raw bytes. A batch sends its files back to back on the one connection. The sender closes the stream after the last byte, but only after the receiver confirmed over the control channel (`file_done` / `drop_done`), because closing earlier can discard bytes the receiver has not read yet.

- The receiver writes to a hidden `.<uuid>.orbitpart` file next to the destination, computes SHA-256 incrementally, and accepts a file only if the byte count equals `size` **exactly** and the hash matches `sha256` (lowercase hex). It then renames atomically (never overwriting) and sends `file_done {ok:true}`. Any failure deletes the partial and sends `ok:false`. A hash mismatch fails only that file. Any other stream failure fails that file and the rest of the batch.
- A sender that keeps sending after the last announced byte is rejected (the last file fails). Cancelling on either side closes the stream; the receiver then deletes its partial.
- The listener closes after one connection, or after 60 s with no connection or no data.
- **Names are a trust boundary.** Receivers keep only the last path component (split on `/` and `\`), drop control characters and bidi overrides, strip leading dots and surrounding spaces, cap the name at 255 UTF-8 bytes (keeping a short extension), and use `file` if nothing is left. Name clashes get ` (1)`, ` (2)` before the extension. The final path must stay inside the destination folder.
- Offers from devices that are not paired are answered with `file_reject {reason:"not_paired"}`. Unanswered offers time out after 60 s.

## 6 Screen stream
The **receiver** opens a one-shot TLS listener on port 0 (the same mutual pinning as §5) and returns the port in `screen_accept`; the **sender** connects. Today only a device sends and the Mac receives (Phase 6); Phase 7 reuses the framing in the other direction.

Frames, back to back: `[u32 BE len][u8 type][u64 BE pts_us][payload]`. `len` counts everything after itself (`9 + payload length`) and is at most 8 MiB (more, or less than 9, closes the stream), and `type` is `0` config, `1` keyframe or `2` frame (anything else closes the stream). The payload is Annex-B H.264.
- `config` carries SPS and PPS (VPS too for HEVC). Send it before every keyframe. A receiver also accepts SPS/PPS inline in a keyframe.
- `keyframe` is an IDR access unit; `frame` a delta. No B-frames: `pts_us` increases with decode order. Real-time, no frame delay.
- The receiver decodes in hardware. After a decode error, a missing SPS/PPS, or when it has to drop frames because the decoder is behind (the input queue is bounded), it drops frames until the next keyframe and sends `keyframe_req {sid}` on the control channel (at most once a second). The sender then makes the next frame a keyframe.
- The stream ends when either side closes it or sends `screen_stop`, or the control connection drops. There is no idle timeout (an encoder may send nothing while the screen does not change), but the listener closes after 15 s without a connection.
- `orbit-sim screen` sends **synthetic** frames (a gradient, a bouncing box and a frame stamp of 64 black/white blocks that carries the frame number and a send timestamp), never the real screen, so tests need no screen permission and show no private content.

### 6.1 Screen vectors
```
screen_offer:  {"codec":"h264","fps":30,"h":800,"sid":"55555555-5555-5555-5555-555555555555","t":"screen_offer","w":1280}
frame: 0000006a7b22636f646563223a2268323634222c22667073223a33302c2268223a3830302c22736964223a2235353535353535352d353535352d353535352d353535352d353535353535353535353535222c2274223a2273637265656e5f6f66666572222c2277223a313238307d

screen_accept: {"port":50001,"sid":"55555555-5555-5555-5555-555555555555","t":"screen_accept"}
frame: 0000004f7b22706f7274223a35303030312c22736964223a2235353535353535352d353535352d353535352d353535352d353535353535353535353535222c2274223a2273637265656e5f616363657074227d

keyframe_req:  {"sid":"55555555-5555-5555-5555-555555555555","t":"keyframe_req"}
frame: 000000417b22736964223a2235353535353535352d353535352d353535352d353535352d353535353535353535353535222c2274223a226b65796672616d655f726571227d

screen stream frame: keyframe, pts_us 0x0102030405060708, payload 00 00 00 01 65 88 84
bytes: 0000001001010203040506070800000001658884
```

## Implementation notes (settled in Phase 1)

- **Who connects.** In v1 the phone/tablet opens the control connection to the Mac (the Mac only listens), so there is one connection per paired device. Both sides still advertise and browse.
- **TLS.** TLS 1.3 minimum, **mutual** authentication: the listener requests a client certificate, so both sides pin. Certificates are self-signed P-256 (ECDSA with SHA-256) with extended key usage serverAuth and clientAuth. The fingerprint is the SHA-256 of the DER certificate; `fp` in the QR is its 64-char lowercase hex, `fp` in the TXT record is the first 16 chars.
- **Verification.** In pairing mode accept any certificate. Otherwise accept only a certificate whose fingerprint equals a paired device's pinned fingerprint. A paired Mac accepts a certificate it does not know only while a pairing code is active.
- **Hello.** Each side sends `hello` as the first frame after the TLS handshake. The Mac treats a connection as an already-paired device only if the `hello` `id` matches a paired record **and** the certificate fingerprint matches that record.
- **Pairing handshake.** The peer (initiator) sends `hello`, then `pair_proof`. The Mac checks the proof (channel binding uses the fingerprints each side observed in TLS: `fpMac` is the Mac's certificate, `fpPeer` is the peer's). If it matches, the Mac stores the peer and replies with its own `pair_proof` (same HMAC value), which the peer verifies before storing the Mac. On any failure the Mac sends `error` and closes. A code is consumed by the first proof attempt, right or wrong. An unauthenticated connection is dropped after 10 s.
- **Ping.** Every 5 s each side sends `ping {ts: unix ms}`; the other answers `pong` with the same `ts`. Any received frame counts as liveness. 15 s (3 intervals) of silence closes the connection. `ping`/`pong` and unknown types never reach application logic.
- **Malformed frames.** A frame whose JSON cannot be decoded is ignored. A length above 1 MiB closes the connection.
- **JSON.** Decoders must accept any key order and ignore unknown keys. The reference encoder sorts keys (used by the vectors below).

## Reconnecting

The Mac only listens, so the device side owns reconnection. Reference implementation: `orbit-sim connect`; delay policy: `Backoff` in OrbitKit.

- **Browse continuously** for `_orbit._tcp` while the app runs (not only when disconnected), and track whether the paired Mac's `id` is present.
- **On disconnect** (TLS closed, ping timeout, or no `hello` within 10 s of connecting), wait, then resolve the Mac's current service endpoint and connect again. The Mac's port can change between runs, so never cache it.
- **Delays** 1, 2, 4, 8, 16, then 30 s for every further attempt, each multiplied by a random factor in 0.8...1.2 (jitter) and capped at 30 s.
- **Reset** the sequence to 1 s once a connection has stayed online for at least 30 s. A connection that drops sooner keeps counting up.
- **Skip the wait** when the Mac's service disappears from Bonjour and then appears again: reconnect immediately (the Mac restarted or changed network). Also reconnect immediately on a local network change if the platform reports one.
- **Otherwise never retry faster** than the schedule, never open a second control connection while one is up, and stop for good on `unpair` or a certificate that does not match the pinned fingerprint.
- The Mac does its own part: it restarts its listener and Bonjour advertisement after any listener failure (backoff 1 to 30 s) and when the network path changes, keeping the same port when it can. Established connections are not touched by a restart.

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

### Optional screen control

A Mac that can control an incoming full-display stream advertises `screen_control_rx`.
After the phone approves Mirror & control and starts the video stream, it can send
`screen_control {sid, enabled}` on the authenticated control connection. The Mac
sends `screen_input {sid, input}` only while the corresponding session is enabled.
The phone accepts commands only from that session's paired Mac. Older Orbit
builds ignore these optional messages.

Input actions are `tap`, `hold`, `swipe`, `back`, `home`, `recents`, `text` and
`delete`. Pointer actions carry `x` and `y`. A swipe also carries `endX` and
`endY`. Coordinates are integers from 0 to 10000, measured from the upper-left
corner of the shared display. A text action carries up to 1024 UTF-8 bytes in
`text`.

A viewer may also send `screen_clock {sid, sent_us}` during an active stream.
Android replies with the same `sent_us` and its current monotonic `phone_us`.
Orbit compares the frame PTS against the lowest-round-trip recent sample for
a capture-to-decode estimate. Display presentation and scanout are outside
this estimate. Older peers ignore this message.

### Optional keyboard and mouse sharing

Both devices advertise `desk_control`. After local approval, Android sends
`desk_share {sid, enabled: true}` for a new UUID on the chosen Mac's authenticated
connection. The Mac can send `screen_input {sid, input}` for that session without
starting a video stream. Android accepts the events only from the same
connection. It revokes approval when the display turns off or the connection ends.

In this session, `move` updates the tablet cursor using normalized display
coordinates. `leave` hides that cursor and keeps the session available for the
next handoff. Android sends `desk_share {sid, enabled: false}` to revoke the
session. Existing mirror-control sessions retain their own session IDs.
