# Protocol vectors

Shared test vectors for the wire formats that are **mirrored by hand** in two languages. Both codecs must
pass every case, so a change on one side that the other doesn't follow turns a test red instead of
silently breaking sync (the Mac once omitted `id` on one-chunk files while the phone wrote it — every file
under 640 KiB then waited out a 30 s timeout).

| File | Format | Swift | Kotlin |
|---|---|---|---|
| `file-frame.json` | the `file` frame plaintext: `u16 BE header-len ‖ header JSON ‖ raw bytes` | `mac/Tests/FileFrameVectorTests.swift` | `mobile/modules/selfadb/android/src/test/…/FileFrameVectorTest.kt` |
| `dir-sanitize.json` | how a peer-supplied `dir` (folder path) is made safe to write under the download folder | `FileFrameVectorTests.dirSanitizeVectors` (→ `FileDropStore.sanitizeDir`) | `FileFrameVectorTest.dirSanitizeVectors` (→ `FileSink.sanitizeDir`) |
| `quic-control.json` | the QUIC control plane: the `q.*` actions, stream channel header, ALPN and shared constants, handshake rules, `stat.caps`, the session gate; and for files the choice of path, the bytes of the QUIC file stream and resuming across the two paths | `mac/Tests/QuicControlVectorTests.swift`, `QuicCapsVectorTests.swift` | `…/QuicControlVectorTest.kt`, `QuicCapsVectorTest.kt` (the Rust core also checks the ALPN: `mobile/native-src/quic-core/tests/vectors.rs`) |
| `stat-lan.json` | the Mac's LAN address hint in `stat`: `lan` (strict `a.b.c.d:port` parsing, RFC 1918 only) and which addresses the Mac writes | `mac/Tests/StatLanVectorTests.swift` (`parse` and `pick`) | `…/StatLanVectorTest.kt` (`parse`) |
| `stat-media.json` | the media fields inside the `stat` plaintext: `media` / `mediaArt` (phone → Mac) and `mediaCmd` (Mac → phone) | `mac/Tests/NowPlayingTests.swift` (→ `NowPlaying.parse`, `MediaCommand`) | `…/MediaStateTest.kt` (→ `MediaState.toJson`, `parseCommand`) |

Not a vector but a contract in the same spirit: **`FileFrame.maxTransferBytes` (Swift) and
`FileFrame.MAX_TRANSFER_BYTES` (Kotlin) must be equal** (1 GiB) — otherwise one side accepts a file the
other then drops. It is the limit of the WebSocket path only; a file over QUIC has none but free space. Both receivers stream chunks to disk, so it is a time/space limit, not a memory one.

## `file-frame.json`

Each case has a `kind`:

- **`roundtrip`** — `params` is what a sender is asked to build, `header` the header JSON it must produce,
  `frame_hex` a canonical encoding, and `parsed` what a receiver must read back out of it. Each side checks
  *both* directions: `parse(frame_hex) == parsed`, and `encode(params)` yields a frame whose header equals
  `header` and whose body equals `bytes_hex`.
- **`fits`** — an over-long name/directory (`*_repeat` expands to the string). The header must stay inside
  the u16 length prefix, with `dir` shed first and `name` shortened, and the chunk fields and bytes intact.
- **`malformed`** — `frame_hex` must parse to nothing.

`ack` frames may carry `have` (leading chunks already stored, for resume); it is `null` in `parsed` when absent.

Headers are compared as **objects**, not bytes: `JSONSerialization` (Swift) and `org.json` (Kotlin) don't
agree on key order, so byte-equal headers would be impossible and add nothing.

Run them:

```sh
cd mac && xcodegen generate && xcodebuild -project LinkToMac.xcodeproj -scheme LinkToMac -destination 'platform=macOS' test
cd mobile/android && ./gradlew :selfadb:testDebugUnitTest
```

When you change the frame format, change the vectors **and both codecs** in the same commit.

### `dir-sanitize.json`

`{name, input, expected}` — `input` may be `null`. ASCII only: Kotlin caps a part at 100 UTF-16 units and Swift at 100
Characters, so the cap isn't pinned for surrogate pairs.

## `stat-media.json`

Media rides inside the existing `stat` frame (every `stat` field is optional and a receiver updates only what is present, so no new frame type and no relay change). Each case has a `kind`:

- **`state`** — `wire` is the `media` object the phone must produce for that track, byte-for-byte in keys (blank `artist`/`album` and an unknown `dur` are *omitted*, not sent empty), and `expect` is what the Mac must read back out of it.
- **`special`** — a non-track state: `{"media": null}` (nothing playing, clear the card) and `{"media": {"on": false, "reason": "no-access"}}` (the phone can't see sessions: no notification access).
- **`absent`** — a stat with no `media` field (battery, proximity): the Mac must leave the card alone.
- **`parse_only`** — Mac-side leniency (an unknown `state` reads as `stopped`, a garbage `media` is ignored).
- **`command`** — a `mediaCmd` the Mac builds and the phone reads (`toggle`/`play`/`pause`/`next`/`prev`, `seek` with ms, `vol` with a level); **`phone_only`** — what the phone must refuse (an unknown action, a seek with no value or a negative one, a stat with no command).
- **`position`** — the progress arithmetic both sides share: `pos + dt × speed` while playing, frozen while paused/buffering, clamped to `[0, dur]` (no upper bound when `dur` is unknown).

The `title`/`artist` in these vectors are made up; the log-privacy rule applies to real ones (never logged).

## `quic-control.json`

The QUIC data plane (plan `docs/plans/2026-11-14-quic-data-plane.md`): the control plane's sections in detail here, all sections with their case counts in the
table below. Each section is `{ description, cases }` like the
other files (`constants` has `values` instead). **This file is the only copy of these rules' expected results** — the Swift and Kotlin tests
hold no case tables of their own — so a rule changes by changing the file, and then both implementations must follow.

- **`constants`** — `alpn` (`ltm/1`: the TLS ALPN id of the data plane, checked by Swift, Kotlin **and Rust**: a mismatch makes no handshake ever
  complete), `max_action_bytes` (4096) and `accept_timeout_ms` (60000).
- **`actions`** — the `q.*` JSON that rides inside a `cmd`. `parse`: `text` (a `{PAD}` marker is filled from `pad`: `{char, to_bytes}` makes the
  whole text exactly that many UTF-8 bytes, `{char, count}` repeats the character), `allow_echo` (default false) and `expect.result`:
  `action` (+ `encoded`, the canonical form: keys in alphabetical order, no whitespace, session id lower case), `unknown` (a JSON object whose
  `a` is missing or not one of the five: ignored quietly so a newer peer can't break an older one) or `invalid` (+ the short `code`: `too-large`,
  `bad-json`, `sid`, `kind`, `reason`, `port`, `fp`, `tok`). `encode`: an action object and the exact string it must encode to — which must
  also parse back to the same action. The golden strings here are what makes the two encoders byte-identical.
  The `video_wish_*` cases (stage 3.3): a `q.req` for `cast` / `cam` may say what picture is wanted (`codecs`, `fps`, `max_res` = the short side);
  a missing or unusable field takes its default and never spoils the request.
- **`channels`** — the first varint of every data stream names its channel: 1 file (bidi), 2 screen (uni), 3 camera (uni). `header`: the bytes a
  sender writes (the shortest varint) and the stream direction. `parse`: the first varint of `hex` as a receiver reads it — `channel` + `consumed`
  bytes, `unknown` (+ `value`: a well-formed varint naming no known channel) or `needMoreBytes`. All four QUIC varint lengths are read, a
  longer-than-necessary form is accepted (RFC 9000 allows it), and only the first varint is consumed.
- **`stat`** (stage 1.4) — the optional `caps` array of the `stat` plaintext, by which each side learns whether the other speaks the QUIC session
  protocol (`q1`). `parse`: a decoded stat object and the update it must give: `absent` (no usable `caps`: the receiver keeps what it has, so a
  battery or proximity stat never clobbers it; also a `caps` that is not an array) or `set` with the known names (unknown names and non-string
  items are ignored; `[]` means "supports none"; names are case-sensitive). `sequence`: steps (`stat`, `offline`) applied in order to a fresh
  `PeerCaps` and the set expected after each. `available`: `quicAvailable` is true only on the LAN-direct link AND with `q1` known.
  `advertise`: what a side writes into its own stat — `["q1"]` when it can serve the protocol, nothing otherwise (both sides keep this off until
  their QUIC piece exists: Mac stage 1.6, phone stage 1.7).
- **`gate`** (stage 1.8) — who may open a session and what the controls show; a full truth table. `incoming`: a peer's `q.req` arrives (`active`, `on_lan`, `kind_supported` → `busy` first, then `relay`, then `unsupported`, else `proceed`). `visible`: the QUIC controls show only on the LAN-direct link AND with `q1` in the peer's `caps` (the same rule as `stat.available`). `outgoing`: this side wants to ask: `hidden` when the peer never announced `q1`, then the same order busy, relay, unsupported, proceed. Swift and Kotlin run every case (`QuicGate`).
- **`handshake`** — who may send what, when, per session. A scenario is `side` (`mac`/`phone`), `asker` (this side sent the `q.req`),
  `start_ms`, optional `timeout_ms`, the `initial` phase and `steps`: `send` (this side wants to send `action`), `receive` (the peer's `action`
  arrives) or `tick` (the clock reaches `at_ms`). `expect` is `{applied: phase}` or `{ignored: code}` for send/receive and `{phase}` for tick; an
  optional `then` is the phase the session must be in afterwards. A phase is `{name, deadline_ms?}` (`awaitingAccept`, `awaitingUser`,
  `awaitingOffer`, `mayOffer`, `offered`) or `{name: "closed", close: "ended"|"timedOut"|"rejected", reason?}`. The offer is always the Mac's;
  with the phone as the asker there is no accept step; an offer before the accept is ignored; after `closed` everything is ignored. Actions in
  steps are built by running their JSON through `parse`, so a session-id case difference is `parse`'s job, not the handshake's.

Run them: Swift and Kotlin as above; Rust with `cd mobile/native-src/quic-core && cargo test --test vectors`. (Kotlin's `build.gradle` declares this
folder as an input of the test task — without that, editing a vector left Gradle's test task UP-TO-DATE and the Kotlin run silently skipped.)

### All sections of `quic-control.json`

The control plane of the QUIC data plane (stages 1.3–1.8) and of the file stream (stages 2.1–2.9; the design is in TECHNICAL.md §5.6). It is the **only** copy of the expected results: neither test suite keeps a case table of its own, so a rule change is a change to this file plus both implementations. Nine sections; each has a `description` (the authoritative statement of its case format) and a list of `cases`:

| Section | Pins | Cases (`kind`) | Run by |
|---|---|---|---|
| `constants` | `alpn` (`ltm/1`), `max_action_bytes` (4096), `accept_timeout_ms` (60000), `ws_file_limit_bytes` (1 GiB: Swift `FileFrame.maxTransferBytes` and Kotlin `FileFrame.MAX_TRANSFER_BYTES` must both equal it, which both suites now check), and the QUIC file stream's `file_header_max_bytes` (4096), `file_name_max_bytes` (200), `file_mime_max_bytes` (255), `file_first_byte_timeout_ms` (2000) and `file_size_max` (2^53 − 1), which all three suites check; `ws_chunk_bytes` (640 KiB) and `quic_block_bytes` (1 MiB), the two resume units | — (`values`) | Swift, Kotlin; the Rust core checks `alpn` |
| `actions` | the five `q.*` actions inside a `cmd`: what parses, what is `invalid` (with a short `code`), what is `unknown` (ignored quietly), and the canonical encoding | `parse` (122), `encode` (16) | Swift, Kotlin |
| `channels` | the first varint of a data stream (1 file / 2 screen / 3 camera): the bytes a sender writes and how a receiver reads any of the four varint lengths, an unknown value, or too few bytes | `header` (3), `parse` (16) | Swift, Kotlin, Rust (`tests/vectors.rs`) |
| `stat` | the optional `caps` field of a `stat`: absent keeps what is known, an array sets it, offline clears it; `quicAvailable`; what a side advertises | `parse`, `sequence`, `available`, `advertise` | Swift, Kotlin |
| `handshake` | who may send what, when (per side and per asker), including timeouts | `scenario` (29): `initial` phase, `steps` of `send` / `receive` / `tick` with `expect` and `then` | Swift, Kotlin |
| `gate` | who may open a session (`busy` > `relay` > `unsupported` > `proceed`), when the controls show, and the outgoing variant (adds `hidden`) | `incoming` (8), `visible` (8), `outgoing` (32): the whole truth table | Swift, Kotlin |
| `file_stream` | **the bytes of one QUIC file stream**: the header message (canonical JSON, limits, strict integers, escapes), the first answer (`have` or a refusal), the last answer (`ok` or a refusal), how many raw bytes follow (`size − have`) and the verdict when the sender closes its side; the header decoder is fed split at every position and must always answer the same | `header_encode` (9), `header_parse` (71), `have_parse` (24), `result_parse` (15), `have_encode` (3), `result_encode` (9), `body_length` (7), `finish_verdict` (5) | Swift (`QuicFileStreamTests`), Kotlin (`QuicFileStreamVectorTest`), Rust (`tests/vectors.rs`, module `file_stream`) |
| `transport` | which path one file takes: `quic` (LAN-direct link and a `q1` peer, no size limit), `ws` (the existing WebSocket path, up to 1 GiB), `waitForLan` (above 1 GiB on the relay with a `q1` peer) or `tooLarge`; clipboard images always `ws`; an unknown size is `ws` unless QUIC applies | `choose` (72): the full cross product 2 links × 3 capability sets × 6 sizes × 2 kinds, including the limit itself and the limit plus one byte | Swift (`FileTransportChoiceTests`), Kotlin (`FileTransportChoiceVectorTest`) |
| `cross_resume` | one half-received file across the two paths (stage 2.7): how many bytes QUIC may count from WebSocket chunks and the reverse, always rounded down | `ws_to_quic` (10), `quic_to_ws` (13) | Swift (`CrossResumeTests`), Kotlin (`CrossResumeVectorTest`) |
| `video` | the header in front of one encoded frame of the phone's screen (stage 3.4), its limits, and the line that asks for a key frame (`constants`). The phone's Rust core writes it, the Mac reads it; Kotlin never sees these bytes | `encode` (6), `decode` (23) | Rust (`tests/vectors.rs`, module `video`: `encode`), Swift (`VideoStreamTests`: `decode`, also cut at every position) |
| `wish` | how the Mac changes its wish while the picture is shown (stage 3.5): the session line `WISH {…}`, and the bitrate a picture typically takes | `parse` (10), `typical` (7) | Swift and Kotlin (`QuicControlVectorTests` / `QuicControlVectorTest`, `wishVectors`) |
| `cast_state` | what the phone says about its picture (stage 3.7): the session line `STATE {…}` with `visible` and `end`, both optional | `parse` (16) | Swift and Kotlin (`QuicControlVectorTests` / `QuicControlVectorTest`, `castStateVectors`) |

Two rules that make the `actions` cases portable: a case's `text` may carry a `{PAD}` marker that is expanded to an exact UTF-8 byte length (so the 4096-byte limit is tested at exactly 4096 and at 4097, and counted in bytes rather than characters, without a 4 KiB literal), and `encoded` is the canonical form — keys in alphabetical order, no whitespace, the session id lower case — which both sides must also parse back to itself (the two codecs write identical bytes because neither relies on its JSON library's key order).

Run them:

```sh
cd mac && xcodegen generate && xcodebuild -project LinkToMac.xcodeproj -scheme LinkToMac -destination 'platform=macOS' test
cd mobile/android && ./gradlew :selfadb:testDebugUnitTest
cd mobile/native-src/quic-core && cargo test
```

**`mobile/modules/selfadb/android/build.gradle` declares `protocol-vectors/` as an input of the unit-test task.** Without it, editing a vector left the Gradle task `UP-TO-DATE` and the Kotlin tests silently did not run.

## `stat-lan.json`

The Mac's LAN address hint (TECHNICAL.md §5.1, "Finding the Mac without mDNS"): the Mac writes `"lan":["192.168.1.10:53124", …]` into its own `stat`, so the phone can reach the LAN-direct server when mDNS multicast does not get through. Two sections, each with a `description` that is the authoritative statement of its rules:

- **`parse`** (45 cases, run by **Swift and Kotlin**) — what a receiver makes of a decoded stat: `absent` (no usable `lan`: it must be a JSON array, so a string, number, object or null changes nothing) or `hints` with the accepted items in order. An item is canonical (four decimal octets without leading zeros, one colon, a port 1024–65535 without sign or leading zero, at most 21 characters), a **private** IPv4 (10/8, 172.16/12, 192.168/16 — the boundaries 172.15/172.16/172.31/172.32 and 192.168/192.169 are cases), duplicates collapse, the first three valid ones are kept, and a bad item is skipped, never fatal.
- **`pick`** (15 cases, **Swift only** — only the Mac builds the field) — which addresses the Mac writes from its interface list: only `en<number>` interfaces that are up *and* running and not loopback, with a private IPv4, ordered by interface number (`en2` before `en10`), at most three, none for a port outside 1024–65535.

The hint is untrusted input on the phone (the LAN handshake still authenticates whoever answers); change the rules in the vectors and **both** parsers (`StatLan` in `mac/Sources/LinkToMac/LanAddressHint.swift`, `StatLan.kt` in the module) together.

## `quic-control.json`: the QUIC file stream (`file_stream`)

One bidirectional stream per file (plan stage 2.2, Faz 2):

```
sender   ->  0x01 (the file channel varint)  ‖  header message
receiver ->  {"have":N}  or  {"err":"…","ok":false}          (N = bytes it already holds, 0 <= N <= size)
sender   ->  exactly size - have raw bytes, then it closes its side
receiver ->  {"ok":true}  (only after the file is in its final place)  or  {"err":"…","ok":false}
```

Every message is `u16 BE length ‖ JSON` (at most 4096 bytes). A sender writes **canonical** JSON (keys alphabetical, no whitespace, `"` `\` and control characters escaped — `\b \f \n \r \t` short, the rest `\u00xx` lower case — everything else raw UTF-8), so the bytes are identical in all three languages; a receiver reads any JSON with the same meaning. Header: `id` (8 lower-case hex), `mime` (1–255 bytes), `mtime` (integer ≥ 0), `name` (1–200 UTF-8 bytes), `size` (integer 0 … 2^53 − 1), optional `dir`; other fields are ignored. A number is an integer only when it is written as one (`1.5`, `5.0`, `1e3`, `"5"`, `true` are not). `header_parse` results: `header` (with the bytes it used; later bytes are the body), `needMore`, or `invalid` — `not-file` (another channel: nothing is answered), `bad-header` (structure or limits) or `bad-id` (checked last, so a structural fault wins). Refusal codes: `space`, `busy`, `bad-id`, `write`, `too-many`, `bad-header`, `size`, `cancelled` (the receiver pressed Cancel, stage 2.9); an unknown or missing code is read as `unknown`. Not pinned: lone surrogate escapes and duplicate keys (JSON libraries differ).

What the three implementations share beyond the codec: the **receiver's rule for a stream that sends no first byte** (Network.framework's reserved, byte-less server-initiated stream) — ignore it after `file_first_byte_timeout_ms` and serve real streams in parallel — lives in the Rust drivers (`classify_incoming`, `tests/file_stream.rs`, 23 loopback tests on real quinn streams); Swift and Kotlin carry only the constant.
