# Link to macOS — Technical Reference

This document covers **how the system actually works** under the hood: the four
processes, the wire protocols between them, the data paths (clipboard, files and folders,
remote lock, telemetry, notification and message mirroring, proximity), and the platform
tricks that make a background clipboard sync possible on a stock Android phone.

The per-directory guides (`mac/CLAUDE.md`, `mobile/CLAUDE.md`, `server/CLAUDE.md`) carry the
file-by-file detail; this document is the *why* and the cross-component contracts. The wire
formats that are mirrored by hand in two languages are additionally pinned by shared test
vectors in [`protocol-vectors/`](protocol-vectors/README.md).

It is the engineering companion to the user-facing [`README.md`](README.md). Where the
README says *"the Android app reads the clipboard through its own ADB"*, this document
explains the dex'd `app_process` daemon, the localhost NDJSON bridge, and the
`WRITE_SECURE_SETTINGS` self-grant that make it survive a reboot.

> **Security note up front:** clipboard payloads are **end-to-end encrypted** with
> ChaCha20-Poly1305 (RFC 8439), keyed by the 32-byte secret established at pairing. The relay
> only ever sees opaque ciphertext — never the key or the plaintext. See
> [§10 Security model](#10-security-model--current-limitations).

---

## 1. System overview

Four separate programs cooperate. Three of them are "yours" (you build/run them); the
fourth is a stock-Android system service the Android app talks to through a trick.

![Component architecture: the Android app (React Native UI, foreground service, ClipboardAgent daemon) and the macOS menu-bar app, linked through the relay or directly over the LAN, with a BLE presence beacon for proximity](docs/images/architecture.png)

### The data paths

| Path | Transport | Touches the relay? | Direction |
|---|---|---|---|
| **Clipboard sync** | WebSocket `clip` frames (images: `file`) | Yes — *or* LAN-direct (§5.1) | Both ways |
| **Files and folders** | On the LAN-direct link with a QUIC-capable peer: one QUIC stream per file (§5.6). Otherwise WebSocket `file` frames, chunked + acked (§5.4) | QUIC: never. WebSocket: yes — *or* LAN-direct (§5.1) | Both ways |
| **Remote lock** | WebSocket `cmd` frames | Yes — *or* LAN-direct (§5.1) | Phone → Mac (`cmd` also carries the Mac → phone QUIC control actions, §5.6) |
| **Battery telemetry** | WebSocket `stat` frames | Yes — *or* LAN-direct (§5.1) | Both ways (Mac↔Phone) |
| **Notification mirroring** | WebSocket `note` frames | Yes — *or* LAN-direct (§5.1) | Phone → Mac |
| **Message (SMS) mirroring + replies** | WebSocket `sms` frames | Yes — *or* LAN-direct (§5.1) | Phone → Mac (mirror); Mac → phone (reply request), phone → Mac (ack) |
| **QUIC data plane** *(files ride on it, and in debug builds the phone's screen, §5.7; audio and camera are planned)* | QUIC (UDP) between the phone and the Mac, set up through `cmd` control actions (§5.6) | No — LAN only (the phone's own hotspot counts, §5.1) | Both ways |
| **App updates** | Sparkle appcast (Mac) / GitHub "latest release" API (Android: the app downloads the APK itself, §3.9) | No — GitHub | GitHub → app |
| **Media (now playing + controls)** | WebSocket `stat` frames (`media`, `mediaArt` / `mediaCmd`, §5.5) | Yes — *or* LAN-direct (§5.1) | Phone → Mac (state); Mac → phone (controls) |
| **Proximity auto-lock** | BLE advertisement | **No** (fully local) | Phone advertises → Mac decides |
| **Proximity distance** | BLE measure → `stat` frame | Yes — *or* LAN-direct (§5.1) | Mac measures → Phone shows |

The clipboard, file, lock, telemetry, notification, and message paths share one connection per
device — the relay, or, on the same network, a **direct link to the Mac** with no relay (§5.1). The
proximity path is completely independent — it works with no internet at all.

### Tech stack

| Component | Language / runtime | Key dependencies |
|---|---|---|
| `server/` | Node ≥ 20, TypeScript (ESM) | `ws`, `pino`, `dotenv` |
| `mac/` | Swift 6 (strict concurrency), SwiftUI + AppKit | AppKit, Network (`NWListener`), CoreBluetooth, CryptoKit, Security, ServiceManagement, UserNotifications, IOKit — system frameworks; the **only third-party dependency is Sparkle** (auto-update) |
| `mobile/` (JS) | Expo SDK 56, React Native 0.85, Expo Router, React 19 | `@expo/ui` (**every screen is native Jetpack Compose**, §3.10), `expo-secure-store`, `expo-camera`, `expo-updates` (OTA), `expo-haptics`, Google Sans Flex + JetBrains Mono (`@expo-google-fonts/*`), `react-native-keyboard-controller`. `uniwind` and Reanimated are still installed but no screen uses them (a `<Host>`'s Compose tree isn't an RN view tree, so Reanimated can't drive it) |
| `mobile/modules/selfadb` (native) | Kotlin (Expo Module) | `libadb-android` 3.1.1, BouncyCastle, Conscrypt, OkHttp 4.12 |
| tests | swift-testing (`mac/Tests`), JUnit 4 (`…/selfadb/android/src/test`) | `protocol-vectors/` run by both |
| `clipboard-agent` | Java → dex | none (reflects into framework `IClipboard`) |

---

## 2. The relay server (`server/`)

A deliberately dumb pipe. It pairs the two ends of a *room* and forwards opaque frames
between them. It never stores anything and never inspects clipboard content.

### Connection lifecycle

1. Client connects to `ws(s)://host:PORT/ws`, authenticated by a `RELAY_AUTH_TOKEN` (the
   operator-defined relay password) passed as `Authorization: Bearer <token>` or `?token=`.
   The check uses `crypto.timingSafeEqual` (`server/src/index.ts`).
2. The first frame **must** be `join` (a `JOIN_TIMEOUT_MS`, default 10 s, drops silent
   sockets). `join` carries `{ room, device }` where `device` is `"android"` or `"mac"`.
3. The relay keeps an in-memory `Map<roomId, Map<device, Conn>>`. A room is capped at
   `MAX_PEERS_PER_ROOM` (default **2**).
4. **Newest-wins:** a reconnecting `android`/`mac` evicts its own stale connection (close
   code `4000`) rather than being rejected — this is what makes reconnect-after-sleep clean.
5. On join, the newcomer gets `{ t: "joined", peers: [...] }`; the existing peer gets
   `{ t: "peer", state: "online", device }`. Disconnect sends the symmetric `offline`.

### Forwarding rules (`server/src/relay.ts`)

- `clip`, `cmd`, `stat`, `note`, `sms`, and `file` frames are `JSON.stringify`'d and sent **verbatim
  to the *other* peer only** — the sender never receives its own echo.
- `cmd` is **fully opaque**: the action plaintext is E2E-encrypted into `nonce`/`ct` (same AEAD
  as `clip`), so the relay can't tell one command from another and forwards it verbatim — new
  remote commands never require a server change, and a malicious relay/room can't forge one.
- `stat` carries **opaque telemetry**, E2E-encrypted into `nonce`/`ct` just like `clip`, and is
  now **bidirectional**: the Mac sends `{level, charging}` (its own battery) and the phone sends
  `{level, charging, name}` (its battery + device name); each side ignores fields it doesn't use.
  The relay forwards it opaquely either direction. `stat` also carries the **media** fields
  (`media`, `mediaArt`, `mediaCmd`, §5.5) — it is telemetry *and* media now; every field is optional and a
  receiver updates only the fields present, so none of them clobbers another.
- `note` carries an **opaque mirrored notification** (phone → Mac), E2E-encrypted the same way;
  the relay forwards it verbatim. Like `stat`, the message type was an additive,
  backward-compatible protocol change (the relay just learned a new type to fan out).
- `sms` carries an **opaque mirrored SMS batch/delta** (phone → Mac); same additive, opaque fan-out.
- `file` carries **opaque clipboard images and opaque file/folder transfers, both bidirectional**:
  the same additive, opaque fan-out. The relay never sees a name, a size or a byte of a file; what
  matters to it is that frames are ≤ 1 MiB (`maxPayloadBytes`), that a peer buffering more than
  `maxPayloadBytes * 8` is dropped, and that a connection is limited to 120 frames / 10 s — which is
  why the senders chunk, window and pace (§5.4). The plaintext format, chunking, acks, resume and
  the folder/size rules are specified in §5.4.
- **Backpressure:** if a peer's `ws.bufferedAmount` exceeds `maxPayloadBytes * 8`, it is
  declared a slow consumer and dropped (close code `4003`) instead of buffering unbounded.
- Logs are privacy-preserving: the `roomId` is redacted to a 6-char prefix, and only
  *ciphertext length* + fan-out count are recorded — never `nonce`/`ct`.

### Hardening

- Per-connection **sliding-window rate limit** (`RATE_LIMIT_MSGS` / `RATE_LIMIT_WINDOW_MS`,
  default 120 / 10 s; `server/src/ratelimit.ts`).
- `maxPayload` of 1 MiB enforced at the `ws` layer (fits an E2E-encrypted clipboard image ~700 KB
  raw after base64); binary frames rejected.
- ws-level **ping/pong heartbeat** (`PING_INTERVAL_MS`, default 50 s — under the front-proxy's
  60 s WS read timeout, and tuned to minimise mobile radio wakeups) with dead-connection reaping
  (`server/src/heartbeat.ts`).
- `GET /health` returns `{ status, rooms, conns, uptimeSec }`.
- Graceful `SIGTERM`/`SIGINT` shutdown (close code `1001`, 3 s force-exit).

### Deployment

Ships as a Docker image (`server/Dockerfile`, `docker-compose.yml`) serving **plain `ws`**.
TLS (`wss`) is terminated by a reverse proxy — the README shows Caddy (automatic Let's
Encrypt) and Nginx configs; nginx-proxy-manager works too. Public endpoint becomes
`wss://<domain>/ws`. The compose file attaches the relay to the proxy's shared Docker network
and **publishes no host port**, so only the reverse proxy can reach it.

> **Runtime-configured endpoint (no baked-in secrets).** The relay address, port, TLS, and
> password are entered at runtime and carried in the pairing QR — nothing is injected at build
> time. The Mac stores them via **Settings ▸ Relay Server** (`ServerSettings.swift`: UserDefaults +
> Keychain) and embeds them in the QR; the phone reads them from the QR (or **Settings → Relay
> server**) into a `ServerConfig` (`server-config.ts`, SecureStore). A `secure` flag selects
> `ws://` vs `wss://`. Only the server still keeps an env file (`server/.env`) for its
> `RELAY_AUTH_TOKEN` / `HOST` / `PORT`.

---

## 3. Android: the hard part

Regular Android apps **cannot read the clipboard in the background** (Android 10+ restricts
`getPrimaryClip` to the focused app / IME). The whole Android architecture exists to work
around that one restriction without root.

The solution: run a small helper process **as the `shell` user (UID 2000)**, which *is*
allowed to touch the clipboard, and have the app talk to it over a localhost socket. The app
gets `shell` privileges by connecting to the phone's **own** ADB daemon over Wireless
Debugging — "self-ADB".

![Self-ADB layers: the Expo module drives libadb-android, which talks TLS to the on-device adbd and launches the ClipboardAgent daemon through app_process; the foreground service connects to the daemon over a localhost socket](docs/images/self-adb-layers.png)

### 3.1 Self-ADB (`AdbManager.kt`)

- Built on **`libadb-android`** (MuntashirAkon, v3.1.1) — a pure-Java ADB client that
  implements **adb-over-TLS + spake2 pairing**, required on Android 11+. (The classic
  `cgutman/AdbLib` doesn't do TLS, so it can't connect to a modern adbd.)
- On first use the app generates an **RSA-2048 keypair + a self-signed X.509 cert**
  (BouncyCastle), persisted in `filesDir` as `adbkey` / `adbkey.pub` / `adbcert.pem`. This is
  the app's ADB identity.
- **Pairing** uses the 6-digit code from Android's *"Pair device with pairing code"* dialog
  over the `_adb-tls-pairing._tcp` mDNS service. **Connecting** uses `_adb-tls-connect._tcp`.
  Both are discovered with `AdbMdns` (NsdManager) because the ports are random and change on
  reboot — `discover()` blocks on a `CountDownLatch` until the service is advertised or it
  times out.
- `isPaired()` only checks whether the local key file exists. **This is a local-only signal
  and can lie:** Samsung/One UI wipes the paired-keys list on a Wireless-Debugging toggle or
  reboot, so adbd may reject a key the app still has. That surfaces as an
  `AdbPairingRequiredException` at connect time, which the orchestrator catches and routes to
  the re-pair screen (see §3.6).

### 3.2 The `WRITE_SECURE_SETTINGS` self-grant trick

After reboot, Wireless Debugging is typically **off**, and you'd normally need to re-open the
dialog and type a code. To avoid that, the app grants *itself* a privileged permission while
it briefly holds a `shell` session:

```
pm grant <pkg> android.permission.WRITE_SECURE_SETTINGS
```

This works because `WRITE_SECURE_SETTINGS` carries the `development` protection flag, so it
*can* be granted over ADB. It must also be declared in the manifest for the grant to stick.
Once held, the app can flip `Settings.Global "adb_wifi_enabled"` itself — turning Wireless
Debugging on, mDNS-connecting, deploying, and turning it back off — **with no code and no
taps on subsequent reboots**.

### 3.3 The privileged daemon (`ClipboardAgent.java`)

A tiny Java program compiled to dex (`clipboard-agent.dex`, built by
`native-src/clipboard-agent/build-dex.sh`), bundled as a module asset, pushed to
`/data/local/tmp/`, and launched with:

```
CLASSPATH=/data/local/tmp/clipboard-agent.dex app_process /system/bin \
  --nice-name=linktomac_clip com.grkndev.clipboard.ClipboardAgent 53123 <SECRET>
```

The trailing `<SECRET>` is the **bridge-auth secret**: a random 32-byte base64 value the app
mints once, persists (`PREFS_UI`, so an unpair can't orphan a running daemon), and passes at
every launch. When launched without it (a stale launcher) the daemon runs in legacy open mode.

What it does, all via **reflection into hidden framework APIs** (it runs as `shell`, so it's
allowed to):

- Resolves `IClipboard` via `ServiceManager.getService("clipboard")` →
  `IClipboard$Stub.asInterface`.
- `read()` / `write()` call `getPrimaryClip` / `setPrimaryClip`, spoofing the calling package
  as `com.android.shell` and adapting argument lists by reflection (`args()` fills `ClipData`,
  listener, package, userId slots positionally so it survives signature drift across OEMs/API
  levels).
- Registers a clipboard-change listener via `addPrimaryClipChangedListener`, passing a
  **dynamic `Proxy`** whose `asBinder()` returns a real `Binder`. The system's
  `dispatchPrimaryClipChanged` callback lands as `onTransact(FIRST_CALL_TRANSACTION, …)`,
  where the agent re-reads the clip and emits it.
- Opens `ServerSocket(53123, … 127.0.0.1)` and speaks **NDJSON** (newline-delimited JSON):
  - app → daemon: `{"cmd":"auth","secret":"…"}` — **required first line** when the daemon was
    launched with a secret. Until it arrives (5 s `soTimeout`) and matches (constant-time
    `MessageDigest.isEqual`), the connection is served **nothing** — no initial clip sync, no
    command handling — and a mismatch/timeout closes it. This is what stops any other app with
    `INTERNET` (auto-granted) from reaching loopback and reading/injecting the clipboard.
  - daemon → app: `{"type":"clip","text":"…","ts":1234}`
  - app → daemon: `{"cmd":"write","text":"…"}`
- A `lastSeen` string suppresses the echo of the agent's *own* writes.

> **Bind the socket before any privileged clipboard IPC.** `main()` starts the `serve()` thread
> (the `ServerSocket` bind) **first**, then runs a best-effort, read-only self-test and the
> listener registration **off the main thread / wrapped so they can't be fatal**. The app's
> `waitForDaemon` only checks this socket, so anything that blocks or throws before the bind —
> e.g. `setPrimaryClip`/`getPrimaryClip` stalling under shell UID on some One UI builds — makes
> the launch look like a failure (`DaemonNotStartedException`) and loops the pairing/reconnect
> screen. That was the second half of issue #5: the old `main()` did a `setPrimaryClip` self-test
> on the main thread *before* binding, so the daemon never bound and `clip.log` stayed empty.
> Keep the bind independent of clipboard reflection, and **flush stdout per line** (`log()`) so
> `clip.log` is actually diagnostic when a start fails. Rebuild the dex (`build-dex.sh`) after
> editing this ordering.

**Detached-daemon trick (the key to survival):** the launch command is wrapped in
`nohup setsid sh -c '…' >log 2>&1 </dev/null &`. `setsid` puts it in a new session so adbd's
process-group kill can't reach it; `nohup` ignores `SIGHUP`; stdio is detached. Result: the
daemon **survives ADB disconnect, Wireless Debugging being turned off, and the app being
killed.** ADB is needed only to *launch* (or relaunch) it — never for the steady-state data path.

**Supervisor loop (issue #31):** `nohup setsid` does nothing against **lmkd/One UI memory
kills**, which take the ~50 MB Java daemon down *without a reboot* (seen in the field on One UI).
So the `sh -c '…'` body is not the bare `app_process` line but a tiny watchdog:
`: linktomac_sup_<port>; while :; do app_process …; <backoff>; done`. The 1–2 MB `sh` supervisor
is a far less attractive lmkd target; when the daemon dies it relaunches it **with the same port
and secret — no ADB, no Wi-Fi, no user** (the FGS bridge retries every 3 s, so sync self-heals
end to end). Healthy runs (≥ 30 s) respawn in 3 s; fast deaths back off 6→12→…→120 s and the
supervisor **gives up after 10 consecutive fast exits** (bad dex / stolen port — `deploy()`'s
self-heal owns that case and re-arms it). Its log lines are prefixed `supervisor:` and never
contain `listening`, so the launch gate can't false-fire. Only a reboot or `killDaemon()` stops
the pair for good. Three contracts around it (all verified on-device):
- **Two-stage kill, supervisor first**: `killDaemon(port)` = `pkill -f 'linktomac_su[p]_<port>'`
  then `pkill -xf 'linktomac_cli[p]'` — a dead supervisor can't resurrect the daemon it just
  lost. The `[]` bracket trick means a shell whose own cmdline contains the pattern text never
  matches itself. The daemon is matched by **exact cmdline** (`--nice-name` replaces argv with
  the bare `linktomac_clip`; its comm stays `main` on One UI, so `pgrep -x` won't find it), which
  spares the *other* variant's supervisor — the marker is **port-scoped** (dev `53125` / prod
  `53123`) so the two installs can't kill each other's supervisor.
- **Launch is self-cleaning, via a separate exec**: `launchDaemon` calls `killDaemon` first in
  its own exec session — `deploy()` launches without killing when the daemon is dead, and a
  leftover supervisor mid-backoff would resurrect the old daemon to duel the new one over the
  port bind. The kill can't ride inline in the launch cmd: the supervisor script (raw marker
  included) is part of that shell's own cmdline, so an inline pkill would kill the launcher
  itself.
- The supervisor script rides inside `sh -c '…'`: **no single quotes** in the body, POSIX
  arithmetic + toybox `date +%s` only.

> **`nohup setsid` is NOT enough on its own — `launchDaemon` must block until the daemon binds.**
> We launch over libadb's `exec:` service, and adbd kills that service's process group when the
> stream closes. A daemon that is still cold-starting (ART/dex load, ~1-2s) gets killed *before*
> `setsid` has fully detached it / before it binds, if the launch returns immediately. So the
> launch command's foreground polls `clip.log` for the daemon's flushed `listening` line and only
> then closes the stream — by which point the daemon is detached + bound and survives. Returning
> right after `echo LAUNCHED` was the third and final face of issue #5: the daemon "launched" but
> never bound (empty `clip.log`, `DaemonNotStartedException`, reconnect loop) — even though the
> exact same dex binds fine when launched over the `shell:` service (which doesn't tear the group
> down). Don't shorten the launch to a fire-and-forget.

### 3.4 The bridge + foreground service (`ClipBridge.kt`, `ClipForegroundService.kt`)

- **`ClipBridge`** is the on-device localhost *client* to the daemon. It connects to the
  per-variant clip port (dev `53125` / prod `53123` — `app.config.ts extra.clipPort`, persisted
  natively as `KEY_CLIP_PORT`), retries with backoff until the daemon's `ServerSocket` is up,
  sends the `auth` line first (the persisted daemon secret — see §3.3), then reads `clip` lines
  and writes `write` commands. `stop()` closes the socket (an `interrupt()` can't unblock a
  parked `readLine()`), and every exit path closes the per-iteration socket so an abnormal read
  error can't leak the fd. The daemon serves connections on **per-connection handler threads
  with newest-wins eviction**: a freshly authenticated bridge replaces (closes) the previous
  live connection, so a wedged old connection can never lock a restarted bridge out.
- **Flap detection**: the backoff only resets after a connection *survives* ≥ 3 s — a daemon
  that accepts-then-drops the bridge (wrong secret, or another install's client evicting ours;
  both happen when two installs share a daemon) no longer produces a silent 500 ms
  "bridge connected" spam loop. Three consecutive short-lived drops = **flapping**: the bridge
  logs the reason once, backs off to 15 s, and `isDaemonAlive` starts reporting `false` so the
  JS heartbeat triggers `autoStart`, whose fast path and `deploy()` both treat a flapping
  bridge as "daemon not ours" and **kill + relaunch it under our secret** (self-heal, no
  reboot needed). A **supervisor respawn is not a flap**: the respawned daemon runs under our
  persisted secret, so the reconnected bridge survives ≥ 3 s and the streak resets. A
  never-binding crash-loop (bad dex) shows as ECONNREFUSED — not accept-then-drop — and the
  same heartbeat→redeploy self-heal clears the crash-looping supervisor too (its kill is part
  of every launch).
- **`ClipForegroundService`** owns the bridge, the link to the Mac (`ConnectionManager` → relay
  and/or LAN), the BLE advertiser, the SMS mirror, and the whole file-send pipeline (§3.8). It
  runs as a **`START_STICKY` foreground service** with type `specialUse|connectedDevice`
  (Android 14+ requires a declared type). Because it's `START_STICKY`, the system restarts it
  with a null intent after a kill, and `onStartCommand` re-reads persisted config
  (`SharedPreferences`) and reconnects everything **with no JS runtime present**.
- Echo suppression on the Android side: when a clip arrives from the Mac, the service stamps
  it into a **time-bounded recent-writes map** (10 s window, consumed on match — a single slot
  bounced rapid A-then-B sequences back to the Mac) and writes it to the device clipboard; the
  resulting `onClip` from the daemon is recognized and swallowed.
- There is no send gate on the phone any more: every captured clip is forwarded. (A "Send copies"
  / "Send images" pair of switches used to live in the phone's Settings; they were removed as
  unneeded. The Mac keeps its own outbound switches.)
- **Clipboard images (`file`, bidirectional):**
  - *Mac → phone (inbound):* `applyFile` decodes the frame's `u16 header-len ‖ header JSON ‖ raw
    bytes` plaintext, writes the image to `cacheDir/clips`, and puts it on the system clipboard as a
    `${applicationId}.selfadb.fileprovider` **content URI** via `ClipboardManager.setPrimaryClip` —
    **directly, not through the shell daemon** (a background clipboard *write* is permitted; the
    daemon holds no read grant to our provider).
  - *phone → Mac (outbound):* a copied image is a `content://` URI on the clipboard, not text. The
    shell daemon can't resolve it without a `ContentResolver`, so it lazily builds a **system
    Context** — a bare `ActivityThread` instance + `getSystemContext()` (deliberately *not*
    `systemMain()`, which would re-prepare the main Looper the daemon already owns) — and reads the
    bytes via `openInputStream`; the clipboard read-grant follows the shell `getPrimaryClip` caller.
    It emits `{"type":"image",…}` over the bridge; `captureImage` fits the bytes under the frame
    budget (`fitImage`) and sends a `file` frame via `conn.sendFile`. Fails soft: if the Context
    can't be built on some OEM build, text sync is unaffected and images are simply skipped.
  - *Confused-deputy guard (outbound, issue #32):* the daemon runs as **shell (uid 2000)** and its
    provider read uses shell's ambient privilege — which can over-read providers a normal app can't
    (MediaStore, Contacts, …). A hostile co-installed app could `setPrimaryClip` a forged `image/*`
    clip pointing at such a URI and have the daemon read + sync it to the Mac. So before reading an
    image URI, the daemon resolves **who set the clip** (`IClipboard.getPrimaryClipSource`) and only
    proceeds if that source could itself read the URI — checked three ways: (1) an explicit URI grant
    or a static provider `readPermission` the source holds (`Context.checkUriPermission`), (2) the
    source **owns** the backing provider (its own FileProvider), or (3) for MediaStore
    (`content://media/…`, which enforces `READ_MEDIA_*` *dynamically* and exposes no static
    permission for (1) to see) the source holds a media read grant. This blocks privilege
    *escalation* only — an app that could already read the content itself is allowed (a plain gallery
    copy lands in case 3). **Fails closed:** if the source or its access can't be determined, the
    image is skipped (text sync unaffected). Our own Mac→phone writes are skipped earlier by the
    `*.selfadb.fileprovider` authority check, so they never reach this guard.
  - *Echo:* the Mac→phone write lands on the clipboard, the daemon re-reads it, and would bounce it
    back — so `applyFile` stamps the raw bytes' **SHA-256** in `recentImageWrites` and `captureImage`
    drops the matching re-capture (the image analogue of the text `recentWrites` map). The outbound
    path forwards unconditionally.

### 3.5 Relay client + BLE beacon (Android)

- **`RelayClient.kt`** is an OkHttp `WebSocket`. It joins as `"android"`, uses OkHttp's native
  `pingInterval` (50 s — under the relay front-proxy's 60 s WS idle timeout, tuned to minimise
  mobile radio wakeups; matches the server's own heartbeat) for keepalive, and reconnects with
  exponential backoff capped at 30 s.
  All state runs on a single-thread executor; late OkHttp callbacks after shutdown are dropped
  rather than crashing (a `RejectedExecutionException` guard — this was a real "crash on pause"
  bug). It sends `clip`, `cmd`, `stat`, `note`, `sms` and `file` frames and hands every received one
  to the service (clips, `file` chunks/acks, `sms` reply requests). `LanClient.kt` is its
  LAN-direct twin (§5.1); `ConnectionManager.kt` keeps exactly one of them joined.
- **`BleAdvertiser.kt`** advertises a **non-connectable** BLE beacon whose only payload is a
  128-bit service UUID derived from the pairing room (see §8). Balanced advertise mode, medium
  TX power. Presence *is* the entire signal — there's no connection or data exchange.

### 3.6 Capture bring-up (`SelfAdbModule.autoStart` + `use-clip-boot.ts`)

**ADB is a capability, not a boot phase.** The self-ADB pipeline buys exactly one thing:
*automatic* clipboard capture, i.e. background clipboard **reads**, which AOSP focus-gates
(§3.3). Nothing else in the app needs it — the relay/LAN link, remote lock, telemetry,
notification + SMS mirroring, and even Mac→phone clipboard and images all run without it. So
`autoStart` runs in the background and its result is *reported*, never routed on: the only route
gate left in `_layout.tsx` is the Mac (relay) pairing. `use-clip-boot.ts` maps the native string
onto a `CaptureState` (`starting` | `live` | `needs-setup` | `pairing` | `error`) plus a
`CaptureSetupReason` (`never-paired` | `debugging-unreachable`). A degraded state is reported in
exactly one place — the Settings ▸ "Automatic capture" row, which opens `adb-setup`, now an
ordinary sub-screen with a header and a working back button. No banner and nothing on Home:
capture being off doesn't warrant interrupting the main screen.

This matters because the old full-screen gate was unescapable exactly where ADB is impossible:
Wireless Debugging needs a Wi-Fi *client* connection, so on Mobile Hotspot it can never come up
(issue #29), and adbd silently drops key trust across a Samsung reboot — which `isPaired()`, a
local key-file check, can't see (§3.1). A working phone↔Mac link was being held hostage by both.

When automatic capture is down, capture degrades rather than stopping: `ProcessTextActivity`
(the text-selection toolbar entry) and `ClipboardReadActivity` (the sticky notification's "Send
clipboard" action) both cost one tap and need no ADB, no Wi-Fi and no permission. Every path —
daemon or manual — funnels through `ClipForegroundService.ingestClip(text, ts, source)`, which
owns echo suppression and the clip history (§6).

`autoStart` therefore starts the **foreground service first**, before touching ADB at all
(and `setRelay` starts it too when the service is down, so a fresh QR pair connects immediately
rather than at the next launch). Previously the FGS was started only on the two ADB *success*
paths, which was invisible behind the old gate and became a total connection failure the moment
the gate was removed.

One `autoStart(clipPort)` call still drives the whole bring-up and returns a state string:

![autoStart decision flow: poll the daemon, then check pairing, enable Wireless Debugging, discover over mDNS, connect, deploy and start, ending in ready, need-pair or need-connect](docs/images/autostart-flow.png)

**Fast-path grace window (issue #29):** step 1 isn't a single instant snapshot — a cold app
launch races the FGS's own `START_STICKY` restart + bridge reconnect, so one bad-luck sample
can lose that race even though the daemon is already up and just hasn't finished (re)attaching
the bridge yet. `autoStart` polls `daemonAlive()` every 300 ms for up to 2.4 s before falling
through to the ADB path — cheap, and small next to the 20 s JS-side ceiling below. This matters
most on **Mobile Hotspot**, where losing the race is unrecoverable: Wireless Debugging can never
come up while the phone is a Wi-Fi *access point* rather than a *client*, so falling into the
ADB path there used to strand the user on a Reconnect screen forever even though the FGS-owned
relay/LAN link, remote lock, and battery/notification/SMS mirroring were all working fine behind
it. That whole class of dead end is gone: the root layout no longer gates on ADB **at all** (its
only gate is the Mac pairing), so every capture state renders the app normally. See "Capture
bring-up" above.

The JS hook (`useClipBoot`) wraps the native call in a **20 s timeout** to flip the UI even
though the native call can (legitimately) still be running. **`adb.connect()` itself is bounded
too (issue #30):** a preflight raw-TCP `Socket.connect(addr, timeoutMs)` (12 s) catches a
half-up adbd that never completes the TCP handshake (Mobile Hotspot, Samsung right after a
Wireless-Debugging toggle), then `AbsAdbConnectionManager.setTimeout()` (12 s) bounds the ADB
protocol handshake wait — safe to bound because libadb runs that handshake on **its own**
persistent thread and the calling thread only waits on a deadline, so this can't repeat the
`d21e16e` regression (that one wrapped the *whole* call, including the raw-TCP phase, in a
throwaway Kotlin thread whose exit broke the connection). Before this, a stalled `connect()` had
no deadline at all: the busy gate in `use-clip-boot.ts` intentionally outlives the 20 s UI
timeout (so a second `autoStart` can't interleave on the shared `AdbManager` — issue #5's
failure class) but never freed, and **Try Again went dead** — no spinner, no retry, forever.
`refreshing` (exposed by `useClipBoot`) now drives the button's spinner/disabled state so an
in-flight retry never looks like a no-op. A timeout is treated as "paired but stuck" → routed to
the recoverable reconnect screen, and the hook re-runs `autoStart` whenever the app returns to
the foreground (covers the user toggling Wireless Debugging in system settings).

> **`adb.connect()` returns `false` only when a session is already live** (libadb's
> `isConnected()` guard) — it is *never* a genuine failure, which always **throws**
> (`AdbPairingRequiredException` / `IOException`). The `AdbManager` is one instance for the
> JS-runtime lifetime, so a link from an earlier `pairAuto`/`autoStart` can still be open here
> — and stale if Wireless Debugging was toggled since. `autoStart` reaches this branch only
> with a **dead daemon it must redeploy**, so it `disconnect()`s any existing session first and
> reconnects fresh. Treating `false` as a failure (the original bug, issue #5) threw "connect
> failed despite mDNS endpoint" and skipped the redeploy, looping the reconnect screen after a
> successful re-pair. Don't reintroduce a `throw` on `connect()==false`.

**Every ADB-touching `AsyncFunction` runs on its own single-thread queue, not Expo's shared
one (issue found 2026-08-01).** `expo-modules-core` dispatches every module's default-queue
`AsyncFunction` — including `expo-secure-store`'s — onto one shared HandlerThread
(`expo.modules.AsyncFunctionQueue`, `AppContext.modulesQueue`). Before this fix, a stalled
`autoStart()` (or `pairAuto`/`deploy`/etc.) blocked that thread, which blocked **every other
module in the app**, not just self-ADB. Concretely: `pairing-context.tsx`'s `loadPairing()`
(SecureStore) queued behind the wedged `autoStart`, and `_layout.tsx`'s Booting gate is
`boot.state === "booting" || pairing === undefined` — the 20 s JS timeout in `use-clip-boot.ts`
only clears the first half, so the user was stuck on "Connecting to Mac…" with no way out except
Force Stop. `SelfAdbModule` now builds its own `HandlerThread` + single-thread `CoroutineScope`
(`adbQueue`) and chains `.runOnQueue(adbQueue)` onto `isPaired`/`pair`/`connect`/`deployAndRun`/
`autoStart`/`pairAuto`/`readDaemonLog`/`killDaemon`/`restartDaemon`/`stop` — still serialized
against each other (preserves issue #5's invariant that only one ADB session-manipulating call
runs at a time), but isolated from the rest of the app.

**libadb's exec-stream I/O has no timeout of its own — only `connect()`'s two phases were ever
bounded.** Decompiling `libadb-android:3.1.1`: `AdbConnection.open` (`openStream`)'s wait and
`AdbStream.read`/`write`'s waits are all bare `Object.wait()`/`Queue.wait()`, no deadline, and
`PairingConnectionCtx` opens its own raw `Socket(host, port)` with no connect timeout either. So
everything `deploy()` does past `connect()` — `pushAsset`, `launchDaemon`, `killDaemon`,
`grantSecureSettings` (all through `AdbManager.runShort`) — could hang forever on a half-dead
session (Wireless Debugging dropped mid-call, a half-trusted adbd). `AdbManager.bounded()` fixes
this: it arms a watchdog `Thread` that, after a deadline, calls `disconnect()` from a thread
other than the caller's (`AdbConnection.close()` does its own unbounded `Thread.join()`, so the
watchdog must never be the blocked thread) — `disconnect()` closes the socket, `interrupt()`s +
`join()`s the connection thread, and `notifyAll()`s every open stream's write lock and read
queue, so the pending `wait()` wakes and throws. `runShort` (15 s default, 25 s for
`launchDaemon`'s longer poll) and each `pushAsset` phase (20 s) are wrapped; `pair()` gets the
same raw-TCP preflight `connect()` already used, since `PairingConnectionCtx`'s socket is outside
`disconnect()`'s reach. A resulting timeout surfaces as `AdbManager.AdbTimeoutException` — a
plain `IOException` subtype, so existing `catch (Exception)` call sites need no changes.

**`cancelAdb()` makes "Try Again" instant instead of racing the native timeout.** It's the one
ADB-touching call that deliberately stays on the *default* Expo queue (not `adbQueue`) — its
whole point is to be reachable while `adbQueue` is occupied. It just calls `adb.disconnect()`,
the same force-wake `bounded()`'s watchdog uses. `use-clip-boot.ts`'s `refresh()` calls it in the
`TimeoutError` branch, right after landing on `needs-setup`/`debugging-unreachable`, so the stuck native call settles
within milliseconds of the JS timeout instead of however long is left on its own internal bound.

### 3.7 The JS ↔ native seam (`ClipBus.kt`)

The Expo module only exists while the JS runtime is alive; the foreground service outlives it.
**`ClipBus`** is the process-wide bridge: the service always posts events here, and the module
attaches/detaches its `onClip` / `onMacClip` / `onMacStat` / `onLog` / `onRelay` /
`onFileTransfer` / `onAppUpdate` callbacks in `OnCreate`/`OnDestroy`. It also holds bounded ring buffers — 400 log lines and 100 Mac-clip
entries — so the Logs and Clipboard-History screens can show events that happened *before* the
JS runtime attached (e.g. an FGS reconnect while the app was swiped away). `lastRelay` and
`lastStat` let a late-attaching UI query the current relay status and Mac battery immediately.

### 3.8 File transfer on Android (`ClipForegroundService`, `SendItem`, `FileInbox`, `FileHistory`)

The wire side is §5.4; this is how the phone implements it. Everything runs in the foreground
service, so a transfer outlives the JS runtime and the activity that started it.

**Ways in.** Four entry points, all ending in `ClipForegroundService.sendShared`:
- **Share sheet** — `ShareActivity` (two targets: `ShareToClipboardActivity` for `image/*`,
  `ShareAsFileActivity` for `*/*` *and* `ACTION_SEND_MULTIPLE`). It can't read a URI after it
  finishes, so a file ≤ 64 MB is **staged** into `cacheDir/outbox` while its grant is alive; a larger
  one is **not copied** — its content URI travels on the start intent with `ClipData` +
  `FLAG_GRANT_READ_URI_PERMISSION` and the service streams it. A share with no stream (a link, a text
  block) is sent as a plain clip.
- **Files screen** — `PickActivity` (invisible, not exported) shows `ACTION_OPEN_DOCUMENT` (multiple)
  or `ACTION_OPEN_DOCUMENT_TREE`, takes a **persistent** read grant, and hands the URIs to the service
  (`submitPick`). The persistent grant is what makes **Retry** possible.
- **Retry** (`retrySend`) — rebuilds the item from the history row's saved `source` URI. It reuses the
  failed row and, because the transfer id is deterministic, resumes (§5.4).
- **Cancel** — the progress notification's action, or the Files screen's in-progress row, both end in
  `cancelShare()`.

**`SendItem`** is what the pipeline sends: a stream opener plus `name`/`size`/`mtime`/`dir`, built from a
staged copy, from a content URI, or from a folder walk. `FolderWalker` flattens a picked tree
(`DocumentsContract`, behind a small `DocTree` interface so a fake can unit-test it): hidden entries
skipped, empty/oversized files, an empty folder and a tree past 1,000 files reported rather than
dropped, depth-capped. `TransferId.of(name, size, mtime, dir)` is the deterministic id.

**The send loop** (`sendAllAsFiles` → `sendAsFile`) runs on one `shareExec` thread, so two sends can
never interleave on one ack window. Per file it holds an ack window of 4 (a `Semaphore`), paces itself at
`RELAY_CHUNK_INTERVAL_MS` = 125 ms **only on the relay** (re-read per chunk via `ClipBus.onLan()`), skips
the chunks the Mac reports it already has (`Transfer.have`, `InputStream.skipFully`), and honours a nack
or a cancel by over-releasing the semaphore so a sender blocked on the window or the final drain wakes at
once. One progress notification covers the whole batch (`Sending 2/5`, `name.ext (50%)`, bar = batch
chunks) and one toast closes it; a dead link (`MAC_STOPPED`) ends the batch, a nack only skips that file.

**Receiving.** `applyFile` handles every inbound `file` frame: a clipboard image goes to the clipboard as
a FileProvider URI (§3.4); a chunk goes to `FileInbox`, which writes it into a temp file at
`seq × 640 KiB` (`RandomAccessFile`) — never a map of chunks — and reports `have`. A chunk is acked once
stored and the last one only after `FileSink.saveToDownloads` wrote the file into `MediaStore.Downloads`
under `Link to Mac/<dir>` (no runtime permission on API 29+); a refused or unwritable file is nacked.
`FileSink.sanitize` / `sanitizeDir` treat the peer's name and folder path as untrusted. A burst of
received files raises **one** updating notification (`postReceivedNotification`).

**History.** `FileHistoryStore` (a bounded 200-row JSON file in `filesDir`, plain Kotlin so it is
unit-tested) records one row per file — `queued → active → done / failed / cancelled` for sends, `done` /
`failed` with the MediaStore URI for receives — and `FileHistory` emits every change as the
`onFileTransfer` event. Only a status change is written; a progress tick stays in memory; a row still
`queued`/`active` when the file is loaded belonged to a dead process and is marked `failed`
("Interrupted"). The JS side (`use-file-history.ts`, `files.tsx`) seeds from `getFileHistory()` and applies
the events.

**Two installs side by side.** The dev (`….dev`) and release builds can coexist (separate daemon ports);
`NotificationListener.isOurs` makes each skip *both* packages' notifications, or each would mirror the
other's transfer notifications to the Mac.

### 3.9 Native self-update (`AppUpdater`, `InstallActivity`, `PackageReplacedReceiver`)

OTA (`expo-updates`) covers JS-only changes. A new APK is a *native* update: the `appVersion` runtime
policy means `expo-updates` never sees it, so it comes from the GitHub `releases/latest` feed (the
same release the Mac's Sparkle appcast is published with). The goal is that the user's whole part is
**one tap on the system installer** — find it, download it and verify it without them.

**The app never installs anything itself.** It downloads, verifies, and then opens the *system*
installer, where the user presses Update. That is deliberate (no silent install, no
`USER_ACTION_NOT_REQUIRED`), and it is also what Android allows an ordinary app.

![Android self-update flow: trigger, check the latest release, download, verify, notify, install through PackageInstaller, then restart the service after the OS replaces the app](docs/images/app-update-flow.png)

- **Why a notification tap.** Android 10+ stops a background app from starting an Activity, so with the
  app swiped away "open the installer when the download finishes" is not possible. A notification tap is
  a user action, which is. With the app open, the update sheet offers the same thing as an **Install** button.
- **"Install unknown apps".** Even opening the installer needs `REQUEST_INSTALL_PACKAGES` *and* the
  per-app switch. `InstallActivity` checks `canRequestPackageInstalls()` and, if it is off, sends the user
  to `ACTION_MANAGE_UNKNOWN_APP_SOURCES` for this package, then carries on from `onResume`. It
  deliberately has **no `noHistory`**, which would finish it on the trip to settings.
- **Verification before "ready".** Android refuses a wrongly-signed APK at install anyway; checking first
  means "ready" is never announced for a file that can't install. It is also what stops a **dev** build
  (`….dev`, a different package) from being offered the release APK. A failure that another attempt can't
  fix (wrong package/key/checksum) is stored `retryable = false`: the periodic check does **not**
  re-download that version every six hours; the sheet's Download still tries on request.
- **Why `MY_PACKAGE_REPLACED`.** An update kills the process and the system does *not* restart the
  foreground service for a replaced package — without the receiver the link to the Mac stays down until the
  app is opened by hand. The broadcast is exempt from the Android 12 background-FGS-start ban. The receiver
  only restarts the service when a relay pairing exists (`ClipForegroundService.isConfigured`).
- **State.** `UpdateRecord` (version, notes, state `idle|downloading|ready|failed`, progress, path, error,
  `retryable`) lives in the `linktomac_update` prefs file as one JSON blob, so the service, JS and the
  notification agree across restarts; a record found `downloading` belonged to a dead process and reads as
  `idle`. Changes reach JS through `ClipBus.onAppUpdate` → the `onAppUpdate` module event. The partial
  `.part` file survives a restart and resumes (`UpdateLogic.resumeOffset`).
- **Settings.** `getAutoUpdate`/`setAutoUpdate` (default on) gate only the *automatic* path; a manual
  check from the About screen / the sheet still downloads on request.
- **Rehearsing it.** A debuggable build honours `setUpdateFeedForTesting(url)`: point it at a local HTTP
  server that serves a fake `releases/latest` JSON and an APK with the same package, a higher `versionCode`
  and the same signing key (cleartext is permitted), to exercise download → notification → installer
  without publishing a release. `UpdateLogic` (version compare, release parsing, resume offset, the record)
  is covered by `AppUpdateTest` (`./gradlew :selfadb:testDebugUnitTest`).

**Mobile data.** The APK is about 180 MB, so the periodic check downloads it on its own only when the active network has no data limit
(`ConnectivityManager.isActiveNetworkMetered`; mobile data is limited, and so is a Wi-Fi marked that way, which a phone's hotspot usually is).
Otherwise the version is recorded as `heldForData`: one "Update available" notification per version, a sentence and the size in the update sheet, and
Download is the user's tap. The next check on an unlimited network downloads it as usual. Until 0.14.0 the updater did not look at the network at all.

### 3.10 The UI layer: native Compose (`@expo/ui`)

None of the clipboard/file/link logic lives in JS; the JS side is a thin control plane over the module, and
since 0.12.0 it draws **only** Jetpack Compose (Material 3, M3 Expressive shapes): each screen is an Expo
Router route whose body is a `<Host>` (`M3Host` / `M3Screen`). A few rules came from the native source and
are easy to break:

- **Theme.** The palette is resolved **once** in `AppearanceProvider` (Settings ▸ Appearance: system / light /
  dark + an accent seed, or the wallpaper colour) and shared through context; every `<Host>` must get
  `useHostTheme()`, every colour comes from `useM3Colors()`. Text goes through `components/text.tsx`, which
  picks the font by *family name* (Compose ignores `fontWeight` on a custom `Typeface`).
- **Motion is native, not Reanimated** (`components/motion.tsx`): `animated()`, `background({animationSpec})`,
  `AnimatedVisibility` and `animateContentSize` run on the UI thread. They animate only when a value
  *changes* (the first composition starts at the target); they call composables, so a modifier list must keep
  the **same shape between renders**; `Surface.color` isn't animatable (`AnimatedSurface` fakes it with a
  background box); `AnimatedVisibility` doesn't play its enter on first mount (`Reveal appear`); the exit runs
  after `visible` flips, so content is *latched* (`useLatched`); and a hidden `Reveal` is a zero-height child
  that a parent `Column`'s `spacedBy` still pads around.
- **No scroll offset from Compose.** The collapsing title on Settings / Notifications
  (`components/collapsing-title.tsx`) reads the title's *window position* (`onGloballyPositioned` re-fires as it
  is re-placed during a scroll): `restY − y` is the scroll offset, fed to an RN `Animated.Value` that drives the
  native header's title. The header is made transparent and the screen paints its own cover (solid across the
  status bar + toolbar, a gradient strip below) because navigation's `headerBackground` is drawn *behind* the
  opaque Host. The toolbar height is assumed to be 56 dp.
- **Long lists.** A `LazyColumn` defers only composition; React Native still creates every child's native view,
  so long lists (Select apps) hand it rows in batches after the screen transition. Bounded lists inside a
  `verticalScroll()` are plain `Column`s (infinite-height constraints crash a `LazyColumn`).
- **Short-lived `matchContents` Hosts** can NPE when unmounted mid-measure — Booting and the update sheet use
  fixed-size Hosts.

---

## 4. macOS: the menu-bar app (`mac/`)

A SwiftUI app with **two surfaces**: a menu-bar item and a **dashboard window**. The menu-bar item is
hand-built on `NSStatusItem` + `NSPopover` (`StatusItemController`) rather than SwiftUI's
`MenuBarExtra`, because the icon has to be a **drag destination** (drop a file on it and the panel
opens with a drop zone) and `MenuBarExtra` exposes no access to its status item; the popover still
hosts the same SwiftUI `MenuPanel`. By default it is a regular Dock app, and both surfaces are
runtime-toggleable (Settings ▸ Appearance: *Show in Dock* flips `.regular` ↔ `.accessory`, *Show in Menu
Bar* adds/removes the status item; `AppearanceStore` keeps at least one visible). Closing the dashboard
leaves the app alive; a Dock click reopens it. The window is a fixed 1280×760 with a chromeless title
bar. Swift 6 with complete strict concurrency; everything observable is `@MainActor`-isolated and async
loops hop back to the main actor on each step. **The only third-party dependency is Sparkle**
(auto-update); everything else is system frameworks. Built reproducibly from `project.yml` via XcodeGen
and ad-hoc signed in `project.yml` (`CODE_SIGN_IDENTITY: "-"`) so local/Debug builds need no Developer
team. **Release builds are re-signed by `scripts/build-release.sh`** with a Developer ID Application
certificate + hardened runtime, notarized and stapled (see `mac/CLAUDE.md`). The Finder Share
extension cannot run while ad-hoc signed (`amfid` refuses it); it works in the Developer ID build.

The UI is **Material 3-flavoured** (mirroring the mobile app): the popover is a compact phone-identity
card (phone render, name, live status dot, tonal transport/battery chips), and the dashboard hosts the
phone panel, a Notifications / Messages tab strip, clip history and Settings.

| File | Role |
|---|---|
| `LinkToMacApp.swift` | `@main` + `AppDelegate`: owns `RelayClient`, `LanServer`, `ProximityMonitor`, `AppearanceStore`, the Sparkle updater and the dashboard window; handles `linktomac://send?id=…` (a one-shot hand-off key, see `ShareHandoff`) |
| `StatusItemController.swift` | The `NSStatusItem` + popover; a transparent overlay makes the status button a drag destination |
| `RelayClient.swift` | The hub (§4.1): relay WebSocket, pasteboard + battery owners, inbound decode of `stat`/`note`/`sms`/`file`, the clip/notification/message stores, outbound `clip`/`stat`/`sms`/`file` |
| `RelayProtocol.swift` | `ClientMessage`/`ServerMessage` (mirror of `server/src/protocol.ts`) and the **`FileFrame`** codec (§5.4) |
| `LanServer.swift` | LAN-direct WS server (`NWListener`) + Bonjour + HMAC handshake; the relay-less twin of the relay path |
| `Config.swift` / `ServerSettings.swift` | Runtime relay endpoint (host/port/TLS in `UserDefaults`, password in Keychain) |
| `ClipCodec.swift` | E2E payload encryption — ChaCha20-Poly1305 (CryptoKit); String + raw-`Data` variants |
| `PasteboardWatcher.swift` / `ImagePrep.swift` | Pasteboard poll + echo stamp (§4.2); fits a copied image under the frame cap |
| `BatteryMonitor.swift` | IOKit power-source poll → outbound `stat` |
| `FileTransfer.swift` | Sender and planner (§4.4): `FileSender`, `AckWindow`, `FileBatchPlanner`, `BatchProgress`, `BurstCounter` — Foundation only, so the test target compiles it |
| `FileDrop.swift` | `FileDropStore` (download folder, safe save/move) and `FileInbox` (disk-backed chunk reassembly) |
| `FileDropZone.swift` | The "drop to send" surface and the `.phoneFileDrop` modifier (dashboard window + popover) |
| `MacNotifier.swift` | Native banners (`UNUserNotificationCenter`), with a foreground delegate and replace-by-identifier |
| `ProximityMonitor.swift` / `ProximityConfig.swift` | CoreBluetooth central, RSSI → lock decision (§8); UUID derivation |
| `ScreenLock.swift` | Locks the screen (§4.3) |
| `Pairing.swift` / `PairingWindow.swift` | Room/key generation, Keychain, the v3 QR |
| `LoginItem.swift` | `SMAppService` auto-start at login |
| `MenuPanel.swift`, `DashboardWindow.swift`, `OverviewPage.swift`, `FilesPage.swift`, `FeaturePanel.swift`, `ClipHistoryScreen.swift` | The popover and the dashboard: phone identity, Notifications/Messages tabs (the Messages tab has the reply composer), clip history |
| `SettingsWindow.swift`, `AppearanceSettings.swift`, `AboutView.swift`, `DashboardComponents.swift` | Settings, appearance, relay, about, shared M3 components |
| `ShareExtension/` | Finder ▸ Share ▸ "Send to Phone" — sandboxed, so it records **everything the share selected** (up to 500 files/folders, in order) in its own container (`ShareHandoff`) and opens ONE `linktomac://send?id=<uuid>` (`NSWorkspace.open`; `NSExtensionContext.open` does nothing for a Finder share extension). Inert under ad-hoc signing, runs in the Developer-ID build |
| `ShareHandoff.swift` | Foundation-only, compiled into the app, the extension **and** the test target so the writer and the reader are one source. `write` (extension) puts `{paths, created}` in `<container>/Data/Library/Caches/ShareHandoff/<uuid>.json`; `consume` (app) returns the paths as `[URL]` and accepts only a canonical-UUID id, a regular file owned by the user, ≤ 1 MiB, well-formed, ≤ 120 s old, 1…500 absolute paths of ≤ 1024 bytes — **one bad path rejects the whole record** — and deletes the record whether or not it passes (single use); leftovers older than 10 min are swept. `maxPaths` (500) equals the extension's `NSExtensionActivationSupportsFileWithMaxCount`: with a smaller activation count Finder hides the entry for a selection the app would accept, with a larger one it would offer a selection the app refuses. `ShareHandoffTests` |
| `DropStaging.swift` | Foundation-only (test target compiles it). Where a dragged **file promise** (Mail attachment, Photos item, Safari download) is materialised before it is sent: `<temp>/LinkToMacDrops/<uuid>/`, one folder per drop, files under their real (sanitised, de-duplicated) names. `fileLikeType` decides whether an item provider is a promise — **only when AppKit's promise markers are present** (a text selection, a link and a bare image are never sent as files; `public.url-name` and `webarchive` would pass any content-type test) — and falls back to `public.data` when the markers are there but no concrete type is (measured with a real `NSFilePromiseProvider`: the type lives on `NSFilePromiseReceiver.fileTypes`, not among the pasteboard types). Staged files must outlive `finishBatch` (a failed row's retry source is the staged URL), so they are swept after 24 h when a new folder is made and **all cleared at launch** (the history that could point at them is in memory). `DropStagingTests` |

### 4.1 RelayClient (Swift)

`@Observable`, `@MainActor`. Uses a monotonic **`generation` counter** so that loops belonging
to a replaced socket bail out instead of corrupting current state — important since
receive/heartbeat run as detached `Task`s. App-level ping every 25 s with a 50 s no-inbound-frame
"pong timeout" that tears down a half-open socket (after sleep/wake or a NAT timeout, *sending*
proves nothing — only receiving does); exponential backoff reconnect capped at 30 s. Joins as `"mac"`.
On a received `clip` it writes to the pasteboard (and appends to an in-memory clip-history ring the
dashboard reads); on a `cmd` it dispatches to a handler: `"lock"`, or — for an action that starts with `{` — the QUIC control actions of §5.6 (`handleCommand` → `onQuicControl`, logging only the *kind* of outcome, never the payload). It also **reports the
Mac's battery** as `stat` frames (`BatteryMonitor.swift`, IOKit power sources) merged with the BLE
proximity reading (§8): pushed the moment a peer connects and whenever either changes; a desktop Mac with
no battery sends only proximity. **Inbound** `stat` is decoded into `phoneBatteryLevel`/`phoneCharging`/
`phoneName` for the dashboard. Inbound `note` frames are upserted by key into the notification ring and
raised as banners (§5.2); inbound `sms` frames feed the message store and resolve reply acks (§5.3);
inbound `file` frames go through `receiveRemoteFile` (§4.4). Two persisted outbound gates
(`sendToAndroid`, `syncImages`, Settings ▸ Clipboard) are the Mac-side switches for one-way flows — the
phone no longer has any. The endpoint comes from `ServerSettingsStore`, so it stays **idle until
configured** rather than dialing a placeholder; `reconnect()` re-dials on a relay-settings change, and
`wss://` is used when the `secure` flag is set. Unpair clears the clip-history, notification and message
stores.

### 4.2 Clipboard watching + echo suppression

`NSPasteboard` has **no change notification**, so `PasteboardWatcher` polls `changeCount`
every 500 ms. Echo suppression is a single-stamp scheme: writing a remote clip records the
resulting `changeCount` as `lastChangeCount`, so the next poll sees "no new change" and doesn't
re-broadcast our own write. Because both the write and the poll run on the main actor, the
stamp is race-free (last writer wins within a poll window).

### 4.3 Remote lock (`ScreenLock.swift`)

Primary path: `dlopen` the private `login.framework` and call **`SACLockScreenImmediate`** —
the same call the system "Lock Screen" uses. It locks in place (no fast-user-switch) and needs
no entitlement, which is fine because the app isn't sandboxed and the hardened runtime is off.
If the symbol can't be resolved on a future macOS, it falls back to
`CGSession -suspend` (drops to the login window).

### 4.4 File transfer on the Mac (`FileTransfer.swift`, `FileDrop.swift`, `FileDropZone.swift`)

The wire side is §5.4; this is how the Mac implements it.

**Ways in.** Every one hands *all* the dropped items to `RelayClient.sendFilesToPhone(_:)` at once: the
dashboard window and popover (`.phoneFileDrop`: an `.onDrop` that resolves **every** provider through a
lock-guarded box; an item with no readable file URL that is a **file promise** is copied from the provider's
temporary file into `DropStaging` and sent from there, anything else is reported instead of ignored), the
menu-bar icon (`StatusDropView.performDragOperation`: file URLs first and authoritative — some sources offer a
URL *and* a promise for one file — otherwise `NSFilePromiseReceiver.receivePromisedFiles` into `DropStaging`,
reported once when all have answered or after 120 s), and a
`linktomac://send?id=…` URL (the Share extension only — the id keys a one-shot record in its container, so a bare `open linktomac://send?path=…` sends nothing). A folder is allowed.

**Planning.** `FileBatchPlanner.plan` flattens the drop off the main actor: folders are walked with
`FileManager.enumerator` (hidden files and nested symlinks skipped, packages sent as trees, at most 1,000
files), each file keeps its folder path as `dir`, and empty / oversized / unreadable things become
`problems` for the summary instead of vanishing.

**Sending.** `FileSender` is **not** `@MainActor` — it blocks on an ack window — and works through a batch
one file at a time on a private serial queue; a drop that arrives mid-batch **joins** it, so there is one
bar and one summary however many drags it took. Per chunk it asks a `Transport` closure to emit on the link
that is up *right now* (LAN, else relay, else the transfer ends at once instead of waiting out a timeout),
paces relay chunks at 125 ms, and uses `AckWindow` — a per-chunk set behind an `NSCondition` — for flow
control. **It replaced a `DispatchSemaphore`:** libdispatch kills the process when a semaphore is
deallocated below its initial value, and a transfer that ended short of its acks (timeout, nack, dead
link) left exactly that behind; the next send crashed the app. The window can also be *failed*, so a nack,
a lost link or a cancel wakes a blocked sender immediately. A refused file (nack) doesn't stop the batch; a
dead link or a silent phone does, because every remaining file would wait out the same 30 s. The id is
deterministic and the loop skips what the phone reports having (`have`) — see §5.4.

**UI.** One determinate bar over the batch's bytes (`BatchProgress.overallFraction`), the file in flight
labelled `name.ext (50%)`, a `3 / 5` counter and a Cancel button; one summary banner at the end.

**Receiving.** `receiveRemoteFile` parses the frame and routes it: `ack`/`nack` to the sender; a chunk to
`FileInbox`, which writes it into a temp file at `seq × chunkRawBytes` (a one-frame file or clipboard image
stays in memory), reports `have`, evicts a stale partial when full, and deletes temp files on completion,
reject, sweep (a 15 s timer while a transfer shows) and at launch. The finished file is **moved** into place
by `FileDropStore.moveIn` off the main actor — recreating the sender's folder under the download folder
from the sanitised `dir` and never overwriting (a clash becomes `photo 2.jpg`) — and only then is the
last chunk acked; a failure nacks. A burst raises one updating banner (`BurstCounter` + a fixed
notification identifier).

---

## 5. Wire protocol (relay)

JSON text frames over WebSocket. The relay reads control frames but treats `clip`/`cmd`/`stat`/`note`/`sms`/`file`
payloads as opaque. Defined in `server/src/protocol.ts`, mirrored by `RelayProtocol.swift`
(Mac) and inline `JSONObject` building in `RelayClient.kt` (Android). `cmd` travels **both ways** since the QUIC work and carries JSON control actions as well as `lock` — see §5.6; the relay is unchanged because it never reads a `cmd`.

```jsonc
// client → relay
{ "t": "join", "room": "<roomId>", "device": "android" | "mac" }
{ "t": "clip", "nonce": "<base64>", "ct": "<base64>" }   // forwarded verbatim
{ "t": "cmd",  "nonce": "<base64>", "ct": "<base64>" }   // action E2E-encrypted, forwarded verbatim
{ "t": "stat", "nonce": "<base64>", "ct": "<base64>" }   // telemetry (battery ± name; Mac also ± BLE prox/rssi ± lan address hints, §5.1), bidirectional, E2E-encrypted, forwarded verbatim
{ "t": "note", "nonce": "<base64>", "ct": "<base64>" }   // mirrored notification (phone → Mac), E2E-encrypted, forwarded verbatim
{ "t": "sms",  "nonce": "<base64>", "ct": "<base64>" }   // phone → Mac: mirrored SMS batch/delta, reply ack; Mac → phone: reply request. E2E-encrypted, forwarded verbatim
{ "t": "file", "nonce": "<base64>", "ct": "<base64>" }   // both ways: clipboard image, file chunk, chunk ack/nack. plaintext = u16 header-len ‖ header JSON ‖ raw bytes (§5.4), E2E-encrypted, forwarded verbatim
{ "t": "ping" }

// relay → client
{ "t": "joined", "peers": ["mac"] }
{ "t": "peer",   "state": "online" | "offline", "device": "mac" }
{ "t": "clip",   "nonce": "...", "ct": "..." }            // the peer's frame, relayed
{ "t": "cmd",    "nonce": "...", "ct": "..." }            // the peer's command, relayed
{ "t": "stat",   "nonce": "...", "ct": "..." }            // the peer's telemetry (battery ± name; Mac also ± BLE prox/rssi ± lan hints), relayed
{ "t": "note",   "nonce": "...", "ct": "..." }            // the peer's mirrored notification, relayed
{ "t": "sms",    "nonce": "...", "ct": "..." }            // the peer's mirrored SMS batch/delta, reply request or reply ack, relayed
{ "t": "file",   "nonce": "...", "ct": "..." }            // the peer's clipboard image, file chunk, or chunk ack/nack, relayed
{ "t": "error",  "code": "room-full" | "bad-join" | "not-joined" | "rate-limit"
                       | "join-timeout" | "bad-message", "message": "..." }
{ "t": "pong" }
```

`room` is validated to 16–128 chars (the base64 of 32 random bytes is 44). Malformed frames
get a `bad-message` error and are dropped.

### 5.1 LAN-direct transport (relay-less)

On the same network (a Wi-Fi both are on, or the phone's own Mobile Hotspot with the Mac on it) the phone can skip the relay entirely and talk **straight to the Mac**. The
roles invert: the **Mac becomes the WebSocket server** (`LanServer.swift`, `Network.framework`
`NWListener` + `NWProtocolWebSocket` — all system frameworks, no third-party deps) and the phone
is the client (`LanClient.kt`, OkHttp). Transport is plain `ws://` (no TLS on the LAN), but
`clip`/`cmd`/`stat`/`note`/`sms`/`file` stay E2E-encrypted, so a sniffer sees only opaque ciphertext. (LAN has no
  relay-side frame cap or rate limit, so files are not paced there — §5.4.)

- **Discovery (hybrid).** The Mac advertises Bonjour `_linktomac._tcp` on its LAN port (default
  **53124**) with TXT `rid = base64url(SHA256(room))[:16]` + `name`. The phone recomputes the same
  `rid` from its stored room and connects only to a matching service (`LanDiscovery.kt`,
  `NsdManager`) — so it finds *its* Mac on a multi-Mac LAN and re-finds it after a DHCP change. A
  manual Mac IP (Settings → Relay server) is the escape hatch when mDNS is blocked. **Discovery runs only where the Mac
  can be** (`ConnectionManager.updateSearch`): while a Wi-Fi network is present (`ConnectivityManager` callback) or the phone's own
  hotspot is on, and there is no LAN link yet; it stops on join. Elsewhere (cellular only) the phone drops discovery — releasing its
  battery-draining Wi-Fi multicast lock — and leans on the relay.
- **Finding the Mac without mDNS.** mDNS alone proved fragile: on a campus Wi-Fi the phone's NSD sent six queries and found nothing while
  the Mac advertised normally (`dns-sd` saw it), so the LAN stayed down for good. `ConnectionManager` therefore keeps a `LanHostBook`
  (`LanHostBook.kt`, plain Kotlin) ordered **mDNS result > the Mac's own hint > the manual seed > the last address that joined**, with the
  address that is *currently* joined first; one that fails twice yields to the next, and a new network clears the failures. (1) The
  **last joined address** is persisted (`SharedPreferences`) and tried the moment Wi-Fi or the hotspot is up, before mDNS answers. (2) The Mac writes
  its private IPv4 addresses into its `stat` as **`"lan":["192.168.1.10:53124", …]`** (`LanAddressHint.swift`: only `en<n>`
  interfaces that are up and running, RFC 1918 only, at most three, only when LAN-direct is on); the phone, without a LAN link,
  tries those it may dial (next point) — over the relay this brings the LAN up whatever the network does to multicast. The hint is **untrusted input**: strict
  canonical parsing (`StatLan`, pinned by `protocol-vectors/stat-lan.json`, run by both sides), a bad item is skipped, a bad field is
  "no information", and the HMAC handshake below authenticates whoever answers. Addresses are never logged (`host`/`addr` are
  forbidden log names); the book and its entries print no address either.
  **IPv6 and failures** (`LanAddress.kt`): an IPv6 address is bracketed in the URL only (the book and the QUIC client keep it raw), a
  link-local one with a zone (`%wlan0`) never enters the book, and of several resolved addresses IPv4 is picked first. One failed attempt
  counts once: the client reports "connecting" again when the retry starts, and only the status that carries an error is a failure. The
  first attempt after Wi-Fi returns often leaves over mobile data and fails, so counting it twice dropped the right address at once.
- **The phone's own Mobile Hotspot (phase 2b).** There the phone is no Wi-Fi client, so the Wi-Fi callback never comes, and Android tells an
  app about its own hotspot only when the app targets API 37 (`ENABLE_MATCH_NON_THREAD_LOCAL_NETWORKS`; we target 36, and 37 also brings a
  runtime permission for the local network). So the phone **looks at its own interfaces every 10 s, only while it has neither a LAN link nor
  Wi-Fi** (`lookForOwnNetwork`; about 1.5 ms of CPU, no radio, and it stops with the CPU when the phone sleeps). `LocalReach` (pure) decides
  on the interface list: a network of the phone's own is an interface that is up, is no loopback, point-to-point, cellular or VPN one,
  belongs to no network the phone has joined for internet access, and has a private IPv4 with a /16 to /30 prefix. USB tethering looks the
  same and is not kept out, but it is not tested.
  **Which address may be dialled** (`LanTargets`): on Wi-Fi every address in the book, as always (a campus network may route between
  ranges); without Wi-Fi **only an address inside a network of the phone's own**. Carriers hand out private addresses too, so anything else
  would look for the Mac inside the operator's network. An address on a network the phone is on right now goes first, however well another
  one worked before; a client whose network is gone is stopped instead of dialling on over mobile data. After Wi-Fi goes, its interface can
  outlive the callback for a moment and look like a hotspot, so the first look comes 2 s later.
  On the hotspot mDNS runs **without** the multicast lock (it is not needed there). No internet and no relay are needed. Everything above the
  link is unchanged: QUIC, clipboard, notifications and commands go the way they go on a Wi-Fi. Measured (Galaxy S24 Ultra, Android 17): an
  unknown Mac found in 0.2–2.2 s with internet and in 0.16 s (median of 75, slowest 1.33 s) without; linked 3.2 s after the Mac had rejoined
  a hotspot that was switched off and on; 3 GB over QUIC in 72–74 s each way (about 41 MB/s, 5 GHz) with 0–12 KB of the app's own mobile
  data. One early run without internet did not find the Mac for 37 s; the cause is unknown and it did not happen again.
  With the phone's Wi-Fi on **as well**, this phone moved its hotspot from 5 to 2.4 GHz: QUIC to the phone then ran at 3–7 MB/s and plain TCP
  at 4–5, so the band is the limit. One transfer nearly stopped for 6–8 minutes at that switch and went on by itself; a second try did not.
- **Auth handshake** (LAN has no relay token/room gate): on connect the Mac sends
  `{ t:"hello", nonce }`; the phone replies `{ t:"auth", proof }` where
  `proof = base64(HMAC-SHA256(key, nonce))`; the Mac verifies in constant time and replies
  `{ t:"ready" }` (else drops the socket). No secret crosses the wire; replay is bounded to a
  single fresh nonce.
- **Auto-switch.** The phone's `ConnectionManager.kt` keeps exactly **one** link live: it prefers
  LAN and falls back to the relay after a short grace window or when LAN drops, switching back
  when the Mac reappears. With no relay configured it's LAN-only. The Mac runs both the LAN server
  and (if configured) the relay client at once; the phone being the sole arbiter prevents
  double-delivery. Outbound `clip`/`file`/`cmd` produced while **no** link is joined (the grace
  window, a socket still connecting) are queued (cap 8, 30 s TTL) and replayed FIFO on the next
  joined edge instead of being dropped.
- **Config.** Carried in QR **v3** (`lport`, `lan`) alongside the relay fields; persisted in
  `ServerConfig` (`lanEnabled`/`lanPort`/`lanHost`). Cleartext `ws://` is permitted via the
  module manifest's `usesCleartextTraffic` (Android) and `NSAllowsLocalNetworking` (macOS); the
  Mac also declares `NSLocalNetworkUsageDescription` + `NSBonjourServices`.

**Quitting.** The Mac closes the phone's LAN socket itself when the app terminates (`LanServer.sayGoodbye`, a WebSocket close with `goingAway`, at most
0.5 s). Relying on the process exit was not enough: with the released build the phone never heard of it and kept the dead link until its 60 s ping timed
out. A Mac that sleeps or crashes still says nothing; that case is `LanDoubt` (§5.6).

### 5.2 Notification mirroring (`note`, phone → Mac)

An Android `NotificationListenerService` (`NotificationListener.kt`) captures every posted/removed
notification once the user grants **"Notification access"** (a special access in system settings,
*not* a runtime permission; opened from the app via `SelfAdbModule.openNotificationAccessSettings`).
It runs in the app process and survives a JS swipe like the FGS. It filters out noise (its own FGS
notification, `FLAG_ONGOING_EVENT`/`FLAG_FOREGROUND_SERVICE`/`FLAG_GROUP_SUMMARY`, and notes with no
title and no text), resolves the posting app's label + launcher icon (scaled to ~72 px, PNG,
base64, memoized per package), and forwards a `note` via the running `ClipForegroundService`
(`sendNote` → `ConnectionManager` → the active `RelayClient`/`LanClient`). The decrypted plaintext:

```jsonc
{ "op": "post" | "remove",        // remove = a phone-side dismissal
  "key": "<StatusBarNotification.key>",  // stable across an update → dedup/replace/remove
  "pkg": "com.whatsapp", "app": "WhatsApp",
  "title": "Mom", "text": "are you coming for dinner?",
  "category": "msg", "time": 1719300000000,  // postTime, epoch ms
  "icon": "<base64 PNG ~72px>" }   // omitted on remove; may be absent
```

The Mac (`RelayClient.applyNotification`) upserts by `key` into an in-memory, newest-first ring
(cap 100; caches icons per package), raises a native banner via `MacNotifier`
(`UNUserNotificationCenter`, gated by the **Notification banners** toggle; the source app's icon
rides as a `UNNotificationAttachment` — though macOS still shows *our* app icon in the banner's
top-left, which is fixed to the bundle for local notifications), and renders the list in the
dashboard's Notifications tab (`FeaturePanel`, with the app icon as each row's badge). Mirroring is one-way (the Mac never sends
`note`) and can be paused phone-side (`setNotificationForwarding`, persisted) without revoking the
system access grant. Cleared on unpair.

### 5.3 Message mirroring and replies (`sms`)

The phone reads its **SMS store** and shows it as real conversation threads on the Mac's Messages
tab. The reader, `SmsMirror.kt`, is **owned by the `ClipForegroundService`** (not a system service),
so it survives a JS swipe like the notification listener. It needs two **dangerous runtime
permissions** — `READ_SMS` (the texts) and `READ_CONTACTS` (resolve sender names) — granted from the
app's settings via `SelfAdbModule.requestSmsAccess`. `READ_SMS` is Play-restricted, but the app is
**sideloaded** (EAS `preview` APK), so the policy doesn't apply. SMS only (no MMS/RCS).

Two paths, both gated by the grant + the **Mirror messages** toggle (`getSmsForwarding`, PREFS_UI,
default on; the soft pause that doesn't revoke the OS permission):

- **Backfill.** `SmsMirror.backfill()` queries `content://sms` for the newest ~200 messages,
  resolves each sender's contact name via `ContactsContract.PhoneLookup` (memoized per address in an
  `LruCache`), and pushes them as chunked `op:"batch"` `sms` frames (≤50 msgs/frame to stay well
  under the 256 KB cap). It runs **on every peer-online edge** (next to `pushBatteryStat(force=true)`
  in `ClipForegroundService`) — because the Mac's store is in-memory, a (re)connecting Mac
  re-receives the history. Idempotent: the Mac upserts by `id`.
- **Live deltas.** A `ContentObserver` on `content://sms` fires on any change; `SmsMirror` queries
  rows newer than the last-seen `_id` and pushes them as an `op:"add"` frame (covers received *and*
  sent messages, since `content://sms` includes both).
- **Only INBOX(1) and SENT(2) rows are mirrored** — DRAFT/OUTBOX/FAILED/QUEUED are skipped in the
  cursor loop, otherwise drafts and failed sends would render on the Mac as messages the user sent.

The decrypted plaintext:

```jsonc
{ "op": "batch" | "add",          // batch = backfill chunk; add = live delta (Mac upserts either way)
  "msgs": [
    { "id": 4711,                 // SMS _id — stable, drives dedup/upsert
      "thread": 12,               // thread_id — groups a conversation (falls back to addr)
      "addr": "+90555…", "name": "Ada",   // name omitted if no contact / no READ_CONTACTS
      "body": "see you then", "date": 1719300000000,  // epoch ms
      "dir": "in" | "out", "read": true }, … ] }
```

The Mac (`RelayClient.applySms`) upserts each message by `id` into an in-memory store (cap 500), and
`conversations` groups them by `thread` (newest activity first) for `FeaturePanel`'s Messages tab —
a thread list that drills into a chat-bubble view (outgoing trailing/`primaryContainer`, incoming
leading/`surfaceContainerHigh`). No delete/edit handling (SMS deletions are rare). Cleared on unpair.

**Replying (Mac → phone), 1:1 threads only.** The `sms` frame type carries the reverse direction as
extra ops — the same move the `file` ack/nack makes, rather than a new frame type:

```jsonc
// Mac → phone: a reply request
{ "op": "send", "corr": "<uuid>", "addr": "+90555…", "body": "on my way" }
// phone → Mac: the outcome, on the same channel
{ "op": "sent",   "corr": "<uuid>", "id": 4712 }        // id only if the phone could record it
{ "op": "failed", "corr": "<uuid>", "error": "…" }
```

The Mac's inline composer (`RelayClient.sendReply`) appends an optimistic `.sending` placeholder (a
synthetic negative `id`, tracked by `corr`; **15 s timeout → `.failed`**) and the phone's ack resolves it
(`applySmsAck`), rewriting the placeholder's `id` to the real SMS-store id when the phone reports one so the
later genuine mirror delta upserts over it instead of duplicating. The phone sends with
`SmsManager.sendMultipartTextMessage` (`SmsMirror.sendReply`), resolving the result from a sent-intent
receiver. It needs the separate **`SEND_SMS`** runtime grant (requested lazily — not bundled with the
mirroring grant). Because the app is not the default SMS handler it generally can't write its own sent
message into the SMS store, so `id` is often absent and the Mac keeps its placeholder as the only record of
that reply. If `SEND_SMS` is missing, the phone raises a one-time notification
(`postSmsSendPermissionAlert`) and Settings shows a **Grant SMS Send Access** row.

**Granting on a sideloaded APK.** Both SMS requests go through `SelfAdbModule.requestWithSettingsFallback`,
which resolves `granted | denied | blocked`. `blocked` means Android refused in under 600 ms — it declined
to prompt, a person can't tap "Don't allow" that fast. That is the sideloaded-APK case: the first request
is blocked as a restricted setting, the user allows it under App info, comes back, and the system *still*
shows no dialog, so the button used to look dead. On `blocked`, Settings shows an alert with the steps
(⋮ → *Allow restricted settings*, then *Permissions → SMS → Allow*) and an "Open App info" button, and the
grant rows carry the same hint until the permission is held.

### 5.4 File transfer (`file`, both directions)

**Two paths, one feature.** Which path a file takes is decided per file, when it is sent (`FileTransportChoice`, Swift and Kotlin twins pinned by the
`transport` vectors). This section describes the **WebSocket path**: the relay, an older peer, and every clipboard image. On the LAN-direct link with a
peer that announced `q1`, a file goes over its own **QUIC stream** instead (§5.6). The Files screens, history, notifications, folder rules, transfer id
and honest receipts are the same; what differs:

| | WebSocket path (this section) | QUIC path (§5.6) |
|---|---|---|
| Size | **1 GiB** per file | no limit but free space; above 1 GiB a file whose link falls to the relay **waits** for the LAN |
| Pieces | 640 KiB chunks, each acked, 4 in flight, paced on the relay | one stream of raw bytes; no chunks, acks or pacing |
| Resume point | whole chunks (`have` = chunks) | whole MiB (`have` = bytes) |
| Half-received file | temp file, kept **10 min**, known only to the running app | kept until **6 h** without a new byte, **survives a restart**: Mac `~/Library/Application Support/LinkToMac/inbox/<id>.qpart` (excluded from Time Machine), phone a pending `Downloads` row plus a register in `noBackupFilesDir` (not in Auto Backup) |
| Shown when incomplete | no | "Incomplete" in both Files screens, removable |
| Cancel | sender only | either side |

A half-received file can continue on the other path (stage 2.7). Once a file has touched QUIC, the QUIC column's retention applies to it.

One frame type carries four things: a **clipboard image**, a **chunk of a file**, and a chunk's **ack** or
**nack**. The plaintext inside the v2 envelope (AAD `"file"`) is

```
u16 BE header-len ‖ header JSON (utf-8) ‖ raw bytes      // raw bytes inside the AEAD, so only the outer `ct` is base64
```

Header keys past `mime` are all optional and additive, so a peer that understands only `mime` still pastes an
image:

| key | meaning | absent means |
|---|---|---|
| `op` | `data` (payload), `ack` (receiver stored one chunk), `nack` (it could not) | `data` |
| `mime` | content type | `image/png` |
| `name` | original file name, for `disp:"save"` | receiver invents one |
| `dir` | relative folder (`Photos/2024`) the file sat in when a folder was sent | the download folder itself |
| `disp` | `clip` (paste it) or `save` (write it to the download folder) | `clip` |
| `id` / `seq` / `n` | transfer id, 0-based chunk index, chunk count; written **even for a one-chunk file** — `id` is what makes the receiver ack | a clipboard image |
| `err` | on a `nack`: why (free text) | no reason |
| `have` | on an `ack`: leading chunks `[0, have)` already stored (resume) | no resume info |

The header repeats in full on every chunk, so chunks may arrive in any order. A header must fit its u16
length: a long `name`/`dir` is shortened (the folder is shed first) rather than wrapped. **The format is
pinned by `protocol-vectors/file-frame.json`**, which the Swift (`FileFrameVectorTests`) and Kotlin
(`FileFrameVectorTest`) codecs must both pass — they are mirrored by hand and drifted once already (Swift
omitted `id` on one-chunk files, so the phone never acked anything small and every such send timed out).
Change the vectors and both codecs together.

**Clipboard image vs. file.** A clipboard image is squeezed to fit one frame (`ImagePrep.swift` on the Mac,
`ClipForegroundService.fitImage` on the phone: downscale + JPEG to ~700 KB raw) so the sealed + base64'd
frame stays under the 1 MiB `maxPayload`, and carries no `id` (so it is never acked). A **file** keeps its
original bytes and is split into **640 KiB chunks**.

**Flow control and pacing.** Two relay limits are load-bearing, because each drops the *connection*, not the
frame: the 8 MiB per-peer send buffer and the 120-frames-per-10 s rate limit. So a sender keeps only **4
chunks unacked** (the ack is flow control, not politeness) and, **on the relay only**, spaces chunks 125 ms
apart (~5 MB/s). LAN-direct has neither limit and is not paced. A chunk unacked for 30 s fails the transfer.

**Honest receipts.** A chunk is acked once it is stored, and the **last** chunk only after the file has been
written to its final place, so "sent" means the file exists on the other device. A file that can't be
written (full disk, a refused write, a cap) is **nacked**, and the sender fails that file immediately with
the reason instead of waiting out the timeout. The sender's window can be failed from outside (nack, lost
link, cancel), which wakes it at once.

**Resume.** The transfer id is **deterministic** — the first 8 hex of SHA-256 of `name|size|mtime|dir` — on
both senders, so sending the *same file again* reuses it. The receiver recognises the partial, every ack
reports `have`, and the sender seeks past those chunks (clamped so the last chunk always goes: it is what
completes the file and earns the final ack). Only the few chunks that were in the ack window when it
stopped are re-sent. No UI is needed — re-drop on the Mac, re-share on the phone, or Retry in the phone's
Files screen. On this path a receiver keeps a half-received transfer for **10 min**; one idle for 2 min stops showing as
"receiving" and may be evicted to make room for a new transfer (a live one never is). An edited file changes
size or mtime and so starts fresh (an edit preserving both can't be told apart). An old peer ignores `have`
and re-sends everything — correct, just slower. Resume needs the *receiver* to still hold the partial, so it
survives a dropped link or a cancel, not a restart of the receiving app (a QUIC partial survives that too, §5.6).

**Size and memory.** The cap of this path is **1 GiB per file** (`FileFrame.maxTransferBytes` / `MAX_TRANSFER_BYTES` —
they must match). Both receivers stream each chunk into a temp file at `seq × chunk size` and move the
finished file into place, so a gigabyte costs one chunk of RAM instead of two gigabytes (holding chunks in a
dictionary is what used to cap files at 64 MB). The phone also sends a large share-sheet file straight from
its content URI instead of copying it into its cache first. Time (≈ 3–4 min per GiB over the paced relay)
and free space are the real limits.

**Folders.** `dir` carries the relative path; both receivers recreate the tree under the download folder.
The path is untrusted input: the twin sanitisers (`FileDropStore.sanitizeDir` in Swift, `FileSink.sanitizeDir`
in Kotlin) split on `/` and `\`, drop empty / `.` / `..` parts, replace `:`, cap a part at 100 characters and
the path at 8 levels, so it can't escape the folder — pinned by `protocol-vectors/dir-sanitize.json`. A
sender walks at most 1,000 files per folder and skips hidden entries and nested symlinks.

**Cancel** is one-sided on this path (over QUIC either side can cancel, §5.6): the Mac drop zone's Cancel and the phone notification's Cancel just stop sending.
There is deliberately no `cancel` op: an *old* peer parses an unknown `op` as a data chunk, so adding one
would corrupt transfers with older apps. The receiver stops hearing from the sender and drops the partial
when it expires.

**Receiver bounds** of this path (an inbound transfer is peer-controlled; §5.6 has the QUIC ones): 2 concurrent transfers, 1 GiB each, no chunk
longer than the chunk size, a temp file name that can't be steered by the (untrusted) id (the phone sanitises
the id into the name; the Mac uses a random one), a 10 min retention, and a purge of leftover temp files at
startup.

**Notifications.** A burst of received files raises **one** updating notification on each side (the first is
named, later ones turn it into "N files" / "N files in Photos"), not one per file; sends raise one progress
notification / bar for the whole batch and one summary.

### 5.5 Media: now playing and controls (`stat`, both directions)

The Mac shows what the phone is playing and drives it. **No new frame type** — the fields ride inside the
existing `stat` plaintext, so the relay is untouched. Pinned by `protocol-vectors/stat-media.json`, which
`MediaStateTest` (Kotlin) and `NowPlayingTests` (Swift) both run.

| Direction | Field | Shape |
|---|---|---|
| phone → Mac | `media` | `{on:true, pkg, app, id, title, artist?, album?, state: playing\|paused\|buffering\|stopped, pos, dur?, speed, can:{prev,next,seek}, vol, volMax}` |
| phone → Mac | `media: null` | nothing is playing any more |
| phone → Mac | `media: {on:false, reason}` | the card can't be shown: `"off"` (the switch) or `"no-access"` (notification access missing) |
| phone → Mac | `mediaArt` | `{id, jpeg}` — cover, base64 JPEG ≤ 256 px, once per track `id` and again on every reconnect |
| Mac → phone | `mediaCmd` | `{a: toggle\|play\|pause\|next\|prev\|seek\|vol, v?}` — `v` = ms for `seek`, a stream level for `vol` |

- **State is sent on change, never as a tick.** `pos` is the position *at the moment of sending*; the Mac
  stamps its arrival and advances `pos + elapsed × speed` itself (`NowPlaying.positionMs`), freezing while
  not `playing` and clamping to `dur`. The phone sends again only when something the Mac shows changed
  (`MediaState.changedMeaningfully`: a seek is a position more than 1.5 s from where playback should be,
  not an ordinary advance), with callbacks coalesced over 250 ms — the relay drops a peer past 120 frames
  per 10 s. `id` = a short hash of package, title, artist and duration, so the Mac knows when its cover is stale.
- **Opt-in.** "Mirror media" (Settings ▸ Mirroring) is **off by default** — what you listen to is personal.
  When it is off the phone still answers the Mac's connect with `media:{on:false,reason:"off"}`, otherwise
  the Mac could not tell "off" from "nothing playing".
- **Needs notification access, never ADB.** `MediaSessionManager.getActiveSessions` only answers a caller
  that names an enabled `NotificationListenerService`, so `MediaMirror` uses the one the app already has
  (`NotificationListener`; `onListenerConnected` pokes the mirror to look again after a grant). Controls
  go through the session's `transportControls` and `AudioManager.setStreamVolume(STREAM_MUSIC)` — plain app
  APIs, no daemon, no Wireless Debugging, so it works on Mobile Hotspot (issue #29). A `SecurityException`
  becomes `no-access`. Which session is shown: the first one that is playing and has a title, else the
  first with a title (`MediaState.pickCurrent`; the platform's list is most-recently-active first).
- The phone refuses a `mediaCmd` it cannot read (unknown action, `seek` without a value, a negative value);
  an app that doesn't offer an action (`PlaybackState.actions`) shows as `can:{…:false}` and the Mac
  disables the button. The Mac sends `seek`/`vol` once, on release (not while dragging).
- Logs carry no title, artist or app name (`check-log-privacy.mjs` forbids `title`/`artist`/`album`).
- **Why every session is watched.** Many players activate their `MediaSession` first and write the title a moment later. The phone used to choose
  a session only when the platform's session *list* changed and only if it already had a title, so it followed nothing, registered no callback,
  and never heard about the title: the Mac's card stayed empty until "Mirror media" was switched off and on. Two sessions that were both already
  listed (one paused, one just started) never triggered a new choice either, so the Mac kept the paused one. `MediaSessionTracker` (plain Kotlin,
  JVM-tested) now watches **every** listed session and chooses again (`MediaState.pickCurrent`, unchanged) whenever any of them reports a
  metadata or playback change. Reproduced and verified on a device with a debug session that is active first and titled 3 s later
  (`mobile/scripts/media-check.sh`).
- Out of scope for now (a possible phase 2, not built): streaming the phone's *audio* to the Mac. It would
  need `MediaProjection` + `AudioPlaybackCapture` (per-session consent, apps may opt out) and a LAN-direct
  binary stream — the relay's 1 MiB frame and 120 frames/10 s limits don't fit continuous audio.

### 5.6 QUIC data plane: control, session and files

> **Status.** The control and session layer (Phase 1) and **file transfer in both directions** (Phase 2) are built and
> first shipped in the pre-release v0.14.0-beta.1. A file takes QUIC when the phone is on the LAN-direct link (§5.1; since phase 2b also on its own
> Mobile Hotspot) and announced `q1`, and the WebSocket path
> (§5.4) otherwise. The phone's screen on the Mac rides on the same session and has its own section (§5.7). Audio and camera are planned
> (`docs/plans/2026-11-14-quic-data-plane.md`). What is described here is what the code does today; the per-component detail lives in
> `mac/CLAUDE.md` (`Quic/`) and `mobile/CLAUDE.md` (`quic/`, `native-src/quic-core`).

**Why.** Large files, screen and media streaming don't fit the WebSocket path (the relay's 1 MiB frame and 120
frames/10 s limits, TCP head-of-line blocking, no datagrams). QUIC gives independent streams and unreliable
datagrams over one UDP port. The WebSocket link stays the **control plane**: it is already authenticated,
end-to-end encrypted and relayed, so it is where a session is asked for, offered and ended.

**`cmd` is two-way.** `cmd` used to be phone → Mac (`lock`). The Mac now sends it too:
`RelayClient.sendCommand` writes it to exactly **one** link — `CommandRoute.choose(lanConnected:relayOnline:)`
picks the LAN-direct link, else the relay, else nothing — and **never queues** (a `q.req` must be fresh). The
envelope is unchanged (v2, AAD `"cmd"`); the phone opens it with `InboundCmd.open`. `true` means a socket took
the frame, not that the phone received it. The relay learns nothing: a `cmd` is opaque to it.

**Control actions.** A `cmd` whose action string starts with `{` is a JSON object with an `a` field:

| `a` | Fields | Meaning |
|---|---|---|
| `q.req` | `sid`, `kind`, and for `cast` / `cam` optionally `codecs`, `fps`, `max_res`, `max_kbps`, `adapt` | "open a session of this kind" (`cast`, `file`, `audio`, `cam`; `echo` only in a debug build). The optional ones are a wish (`max_res` = the picture's short side in pixels): a missing or bad one means the default (`h264`, 60, 1080, the bitrate such a picture typically takes, `true`) and never a refusal, and the phone has the last word |
| `q.accept` | `sid` | the asked side agrees |
| `q.offer` | `sid`, `port`, `fp`, `tok` | **always the Mac's**: where to connect (`port` 1024–65535), the SHA-256 fingerprint to pin (`fp`, 64 lower-case hex), the single-use session token (`tok`, unpadded base64url of 32 bytes) |
| `q.reject` | `sid`, `reason` | `busy`, `relay`, `unsupported`, … |
| `q.end` | `sid` | best-effort "this session is over" |

Rules (identical on both sides, pinned by `protocol-vectors/quic-control.json`): at most 4096 UTF-8 bytes, `sid` a
canonical UUID (lower-cased), `port` a JSON **integer**, an object with a missing or unknown `a` is **ignored
quietly** (so a newer peer can't break an older one — an old Mac that predates all this simply drops the frame),
anything else malformed is `invalid`. Encoding writes keys alphabetically so both sides produce the same bytes.
Either side may ask; if the phone asked there is no accept step; an offer before the accept is ignored.

**Capabilities and the gate.** Each side learns whether the other speaks this protocol from the optional
`caps:["q1"]` of its `stat` (§5.5): a `stat` without a usable `caps` never changes what is known, an array sets it,
`[]` means none, and the set is cleared when the peer leaves both links. `QuicGate` is the one place that decides
who may open a session: **busy** (a session is already running — checked first so it is never disturbed) >
**relay** (QUIC runs on the LAN-direct link only) > **unsupported** (that kind isn't served here); the UI shows the
controls only on the LAN link with `q1` announced. A session also ends when the LAN-direct link goes away
(phone: `ConnectionManager`'s `onLanLost`; Mac: `onLanPeerLost`). Measured on a Galaxy S24 Ultra: the phone's
session ends 1.7 s after Wi-Fi is switched off, the Mac releases its socket 4.2 s after (bounded by the phone's
relay reconnect); a phone that vanishes without a trace is noticed by QUIC's own 30 s idle timeout, because the
Mac never pings it.

**The QUIC connection.** The Mac listens on UDP (preferred 53125, else a free port), TLS 1.3, ALPN `ltm/1`, with a
long-lived self-signed P-256 identity in its login Keychain (`QuicIdentity`, hand-built DER because macOS can't
create certificates). The phone is a `quinn` + `rustls` client (`mobile/native-src/quic-core`, behind a thin JNI):
it accepts **only** a certificate whose SHA-256 equals the `fp` of the offer — host name and clock are ignored —
and connects by IP literal. The first bidirectional stream is the **session stream**: the client writes the 32 raw
token bytes; the Mac answers `OK\n`, or `NO\n` + FIN (then the client closes — Network.framework can't), and later
maybe `END\n` or, while it shows the phone's screen, `KEY\n` and `WISH {…}\n`; a line a side does not know is ignored. A token is single use, a wrong one refuses only that connection (up to 4 may wait at once, so a
stranger on the LAN can't lock the real phone out). Every later stream starts with a channel varint (1 file
(bidi), 2 screen, 3 camera (uni)); datagrams are accepted only after authentication. Time limits: token within 5 s
of the connection, offer valid 30 s, idle 30 s (the client also sends a QUIC keep-alive every 5 s), accept 60 s;
the phone waits 10 s for an offer and 12 s for the connection.

**The file stream (Phase 2, stage 2.2).** One bidirectional stream per file, started with the file channel varint `0x01`. The sender writes a header message (`u16 BE length ‖ canonical JSON`: `id` 8 lower-case hex, `mime`, `mtime`, `name` ≤ 200 bytes, `size` ≤ 2^53−1, optional `dir`; at most 4096 bytes); the receiver answers `{"have":N}` (the bytes it already holds, so a resumed file skips them) or a refusal `{"err":"space|busy|bad-id|write|too-many|bad-header|size|cancelled","ok":false}`; the sender writes exactly `size − have` raw bytes and closes its side (no chunks, no ack window, no pacing: QUIC is reliable and ordered); the receiver answers `{"ok":true}` only **after the file is in its final place**, which is the delivery receipt, or a refusal (`size` for a stream that ended short or carried more, `write` for a disk that failed). A receiver recognises a file stream by its first byte; a bidirectional stream that sends none within 2 s (Network.framework's reserved, byte-less server-initiated stream) is ignored and never delays a real one. Pinned bytes: `protocol-vectors/quic-control.json` section `file_stream`; code: `QuicFileStream` (Swift, Kotlin) and `quic-core/src/file.rs` (Rust, which also holds `send_file` / `receive_file` / `classify_incoming`).

**Receiving on the phone (Phase 2, stage 2.3).** The Rust client accepts the bidirectional streams the Mac starts, judges each by its first byte and, for a file, emits `FileOffer(key, header)`. Kotlin (`QuicFileInbound` on its own thread, rules in `QuicFileReceiver`) answers through `QuicCore.fileDecide`: a refusal code, or a **detached file descriptor** of a pending MediaStore row plus `have`; the core then owns that descriptor and closes it even when the answer is late. The body is written into it in blocks of at least 1 MiB (quinn hands the stream out in ~1.4 kB parts; a write per part cost about a millisecond each), then the core syncs the file and emits `FileWritten`; only when Kotlin has **published the row** (`IS_PENDING=0`, after checking that the file is exactly `size` bytes) and answers `fileFinish(Ok)` does the Mac hear `{"ok":true}`. Every offer ends with exactly one `FileWritten` or `FileFailed`. **Where the data goes:** straight into `Download/Link to Mac[/<dir>]` as a pending row, never into a private temporary file, so there is no copy at the end and no second copy of the file on the disk. **Resume:** the register (`<noBackupFilesDir>/inbox/journal.json`, written atomically) maps the transfer id to the row; a row is trusted only while it exists, is still pending, is ours and was meant for a file of this size, and `have` is the file's real length (from the descriptor, not the SIZE column) rounded **down** to a whole MiB, because the last block of an interrupted write may be torn. **Free space:** the rest of the file plus 64 MiB, or the Mac hears `space`. **At most two transfers at once** (`too-many`), one per id (`busy`). **Janitor:** MediaStore's own expiry of pending rows cannot be set on the target phone (a fixed seven days), so at every service start and after every failed transfer the app deletes its OWN pending rows under `Download/Link to Mac%` that are not running and are either in the register and quiet for more than six hours, or not in it and added more than an hour ago (a younger one may be a WebSocket save in progress); nobody else's rows and no finished file are ever touched. Measured on the phone (Galaxy S24 Ultra, campus Wi-Fi, 2 GB pushed by the Mac's Debug build): the SHA-256 is right, the Mac's elapsed time and the phone's accepted→published time differ by 0.06 s (no step after the last byte), the free space fell by about the file size (not twice), and a `kill -9` at ~211 MB resumed after exactly 202 MiB. The library grew by 178 KB (2,335,320 B at the end of Phase 1 → 2,513,664 B) once the file code, `serde_json` and `tokio` `fs` were really linked. Code: `quic-core/src/{file,client,jni_api}.rs`, `quic/{QuicFileReceiver,QuicFileInbound,PendingJournal,MediaStorePending}.kt`; device scenarios `mobile/scripts/quic-device-test.sh file|filebig|fileresume`.

**Receiving on the Mac (Phase 2, stage 2.4).** `QuicListener` hands every bidirectional stream of the file channel to a small state machine (`driveFile`): the header is decoded (`QuicFileStream.HeaderDecoder`, which reads the channel varint itself, so the listener only peeks at it), `QuicFileInbox.offer` decides, the Mac answers `{"have":N}` or a refusal, the body is written, `finish` moves the file, and the result goes out. **Rules** are pure (`QuicFileReceiverRules`, the same order of checks as the phone's): the id is checked first, because it becomes a file name (`<id>.qpart`; anything but 8 lower-case hex is `bad-id` before any file is touched), then at most two transfers at once (`too-many`), one per id (`busy`), the resume point, and free space. **The partial file** lives in `~/Library/Application Support/LinkToMac/inbox/`, not in the temporary folder (macOS may empty that while a transfer sleeps), and the folder is excluded from Time Machine on every use. **Resume:** an existing `<id>.qpart` is cut to its last whole MiB (the last block of an interrupted write may be torn) and `have` is that length; a partial longer than the file is thrown away. **Free space** (same 64 MiB margin as the phone): `size − have + 64 MiB` on the volume of the partial file, and when the save folder is on **another volume** (`volumeIdentifierKey` differs, so the final rename becomes a copy) also `size + 64 MiB` there. **Back pressure:** the stream is read in pieces of at most 1 MiB, collected to 1 MiB before one write, and the next read is asked for only when the write is done, so QUIC's flow control slows the phone to the disk's speed. **Finishing:** the length must be exactly `size` (a FIN that comes early is `size` and deletes the partial), the file is synced and moved into the save folder with the existing `FileDropStore.moveIn` (collision names, folders from `dir`), and only then does the phone hear `{"ok":true}`; the notification and the Files history row come from the same `recordReceivedFile` the WebSocket path uses. **A broken transfer is not a short one:** a stream that ends with an ERROR (the connection was lost) abandons the transfer and keeps the `.qpart` for a resume, whereas a FIN with too few bytes is a protocol violation. **The slot stays until the move is over**, and the move runs on its own queue: a copy to another disk moves no byte over the connection for as long as it takes, and `QuicFileInbox.hasActive` is what keeps the session from being ended as idle meanwhile (found on a device: 2 GB to an external disk, the session was ended 20 s after the last byte while the file was still being copied, and the phone saw a broken transfer although the file was saved; `QuicFileReceiveIntegrationTests` reproduces it with a slow mover). At launch, `.qpart` files untouched for more than six hours are deleted (stage 2.6, below). **The phone's debug sender** exists only to try all this on a real device before the real sender (stage 2.5): `Client::send_test_file` opens a bidirectional stream and runs `send_file` over `PatternReader` (the pattern `(i·31+7) mod 251`), reached only through the debug-only `QUIC_FILE_PUSH` broadcast; its Rust code is in the shipped library (the crate has no debug configuration), which grew by 20 KB (2,513,664 B → 2,534,064 B). **Measured** (Galaxy S24 Ultra → Mac Debug build, campus Wi-Fi): 64 MB in 3.6 s with the right SHA-256; 2 GB in 83.4 s (24.5 MB/s) into a folder on the Mac's own disk and in 126.5 s (16.2 MB/s, the move included) into a folder on an external disk, both with the right SHA-256 and nothing left in the inbox folder; a Mac killed with `kill -9` at ~201 MB resumed after exactly 191 MiB and the 1 GB file was right. Code: `mac/Sources/LinkToMac/Quic/{QuicFileReceiver,QuicFileInbox,QuicListener}.swift`; tests `QuicFileReceiverTests`, `QuicFileInboxTests`, `QuicFileReceiveIntegrationTests` (the real listener against `echo_client`'s `file`, `file-many`, `file-short`, `file-cut`, `file-stall`); device scenarios `mobile/scripts/quic-device-test.sh macfile|macfilebig|macfileext|macfileresume`.

**Sending (Phase 2, stage 2.5).** Both real senders are on. `FileTransportChoice` is now acted on, per file and at send time (`FileSender` asks again for every file, since the link can change between files): QUIC when the phone is on the LAN-direct link and announced `q1` (no size limit), the WebSocket path otherwise (≤ 1 GiB), a wait for the LAN above that without one (stage 2.8, below). The planner no longer caps the size. **A session is made on demand**: the `file` kind is served and auto-accepted in every build; the sending side asks (`q.req {kind:"file"}`; the Mac as `QuicServer.ensureSession`, the phone as `QuicManager.ensureFileSession`, several callers sharing one request), waits at most 10 s for the offer, and keeps the session while a transfer runs (it is not idle); 30 s after the last transfer the existing idle rule closes it. When no session can be had, a file ≤ 1 GiB still goes the WebSocket way. **The Mac's sender** (`QuicFileSender`, one instance per file, scripted fakes in `QuicFileSenderTests`): header, the phone's `have`, then 1 MiB blocks with at most 4 queued (with a rate limit set: 64 KiB blocks, ≤ 1 MiB queued, each waiting for `TokenBucket` tokens, the rate changeable while it runs), the FIN as its own empty final message right after the last data (stage 0.6), and **"delivered" only on the phone's `{ok:true}`**; a source that gives fewer bytes than promised ends the stream with a reset so the phone keeps its partial file. `QuicFileRoute` is the blocking glue `FileSender` calls (session, stream, cancel flag polled every 200 ms); progress is what the stack has taken, capped one byte below the size until the receipt. **The phone's sender** is the Rust core: `Client::send_file(key, header, fd)` takes a detached descriptor (`ParcelFileDescriptor.detachFd`, so no byte crosses JNI), skips the phone's `have` by `seek` (reading and discarding when the descriptor cannot seek), reports `FileProgress` (every 1 MiB, at most 4 times a second, the first one at once) and exactly one `FileSent` (delivered / refused with the Mac's code / cancelled / broke) before `Closed`; `cancel_file` **resets** the stream (a quinn `SendStream` that is merely dropped is FINISHED, which the Mac would take for a short complete file and delete its partial). Kotlin's `QuicFileSender` blocks the existing batch thread, so notification, Files history, cancel and result sentences are unchanged; it owns the descriptor only when it never reached the core (`SendStart`). Ids are the existing deterministic `SHA-256(name|size|mtime|dir)[:8]`, so sending the same file again resumes in either direction (`have` a multiple of 1 MiB). **One file on both paths (stage 2.7).** A half-received file continues on the other path, in either direction, because the two receivers hand it to each other. The numbers are four pure functions (`CrossResume`, Swift and Kotlin twins pinned by the `cross_resume` vectors): WS → QUIC the partial covers `chunks × 640 KiB` and the QUIC receiver answers that rounded DOWN to a whole MiB; QUIC → WS the QUIC rounding comes first, then `floor(have / 640 KiB)` leading chunks count as stored, **never the last chunk** (it always crosses the wire: it is what completes the file). *QUIC → WS:* the WebSocket inbox, on the first chunk of an id, opens an idle QUIC partial (Mac: `<id>.qpart`; phone: the pending MediaStore row through `WsBridge.claimForWs`, written at `seq × 640 KiB`, never shortened) and finishes IN it (Mac: the `.qpart` goes through `moveIn`; phone: `IS_PENDING=0`, no copy). A QUIC partial is never deleted by the WebSocket TTL or eviction (only its 6 h rule) and the QUIC side answers `busy` for an id a WebSocket continuation is writing. *WS → QUIC:* the QUIC offer takes the WebSocket partial over (Mac: its temp file is renamed to `<id>.qpart`; phone: the prefix is copied into a new pending row), except while a chunk arrived less than 3 s ago (`busy`); a QUIC partial that already exists wins. **The sender falls back by itself:** when a QUIC stream breaks mid-file, `FileSender` / `sendAsFile` ask the transport rule again every 0.5 s for up to 20 s (`QuicFallback`); `.ws` (link now on the relay, ≤ 1 GiB) continues the SAME file over the WebSocket path from the receiver's `have`; still `.quic` gets one more QUIC attempt, then the error. There is NO mid-file upgrade from WebSocket to QUIC: a WebSocket file ends as one, and sending it again later resumes over QUIC. **Which link is in use (Mac):** the phone keeps exactly ONE link joined (a joined LAN link stops the relay), but either one can still look up after the phone has left it: a phone that vanishes says no goodbye, the LAN socket looks connected for about a minute and the relay lists the phone for another 50–100 s (its ping interval is 50 s). So `PhoneLinks` keeps the order of the news, and while both look up **the link the phone joined last wins**; the relay reports every join, also one that replaces its own stale socket. Files and QUIC sessions are routed by it (`RelayClient.lanIsActive`). Both directions were found by device tests: with the bare LAN state a file waited 30 s on a dead socket (stage 2.7), and with "the relay always wins" the same happened to a phone that lost mobile data and came straight back to the Wi-Fi (stage 2.11). Wire reality check: the first QUIC connection after the Mac app starts still times out once (stage 2.3 finding, cause not found); a file sent right then silently goes the WebSocket way, which is why the device scenarios warm QUIC up first.

**After a restart (stage 2.6)** the Mac's `QuicFileInbox.scan()` (at launch) and the phone's `QuicFileReceiver.partials()` (from the register and the MediaStore row) rebuild the list of partials from the disk; a partial is deleted only when it has been quiet for more than 6 h, and anything in the inbox folder that is not `<id>.qpart` (or its `<id>.json`, stage 2.9) is left alone.

**Waiting for the LAN (stage 2.8).** A file over 1 GiB cannot follow the link to the relay, so it pauses instead of failing: it leaves its batch (the next files go on), shows as "Waiting for local network" in the Files list of the side that sends it, and is sent again by itself, with the same transfer id and so from the receiver's `have`, once the transport rule says QUIC again. That is the LAN-direct link AND the peer's `q1`, not the link alone: `caps` arrive in a `stat` a moment later, so both sides check on every link change and every stat (`resumeWaiting`). The rule itself (`FileTransportChoice.choose`, the vectors) is unchanged; on top of it `orWait(PeerCaps.lastSpokeQuic)` turns "too large" into the wait while the peer's capabilities are briefly unknown, between the LAN dropping and the relay joining. A file only QUIC can carry also settles and tries once more when no session could be had. The user can stop a wait; Clear and the row limit never remove one, and unpairing drops them all (a file meant for one Mac or phone never goes to another by itself). **Phone:** `quic/LanWait.kt`, status `waitForLan` in `file-history.json`, so it survives a service restart when the row has a readable `source` (picker sends; the share sheet refuses files over 1 GiB anyway), otherwise it becomes `Interrupted`. **Mac:** `BatchResult.waiting`, `RelayClient.waitingItems`; in memory like the rest of the Mac's file history, so quitting forgets it.

**A side that vanishes without a goodbye (stage 2.11).** A sleeping Mac closes nothing. The QUIC stream breaks after 30 s, the rule is asked for 20 s more and one more attempt is made, all within about a minute, while the phone's LAN socket learns of the death from its own 60 s ping (60-120 s) and the Mac, which never pings, may not learn of a vanished phone at all. In that window the rule still says "LAN, QUIC". So when a file only QUIC can carry (over 1 GiB) has failed twice and the rule still says LAN, the sender **doubts the link**: the phone reconnects its LAN socket (`ConnectionManager.recheckLan`), the Mac drops the phone's (`LanServer.dropPeer`; a phone that is there dials again), and a fresh LAN authentication is awaited for 10 s. No answer: the file waits for the LAN like any other. An answer means the other side is awake and QUIC itself is failing: the file is tried again, but the third time in a row without 1 MiB of progress it fails (`LanDoubt`, twins in `quic/LanDoubt.kt` and `Quic/LanDoubt.swift`). Rounds without an answer are never counted, so a long sleep cannot fail a file. On mains power a sleeping Mac with "Wake for network access" is woken for 45 s at a time by the transfer itself and simply finishes it; on battery it stays asleep and the file resumes after the wake.

**Cancelling, progress and incomplete files (stage 2.9).** Over QUIC **both** sides can cancel (a WebSocket transfer keeps its one-sided cancel, §5.4). A *sender* that cancels resets the stream; the receiver treats it as a broken link, so it keeps the partial and reports no error. On the Mac this needs `streamApplicationErrorCode` set before `NWConnection.cancel()`: a plain `cancel()` ends the stream with a FIN, which the phone read as a file that is too short and reported as "Couldn't save file". A *receiver* that cancels first writes `{"ok":false,"err":"cancelled"}` and stops the stream about a second later. The code is what tells a decision from a lost link, which would be retried by itself (stage 2.7). The sender then stops its **whole batch** (rows "Cancelled", no error notification); otherwise the next file of a folder would start at once. For this to work both senders listen for the answer **while the body is still flowing**, wait up to 2 s for it after a write error before they call the link broken, and treat an `ok:true` before the end of the body as broken. This also fixed an earlier fault: a refusal in the middle of a file (a full disk, say) was taken for a lost link and the file was sent again. A cancel that comes after the last byte is ignored. Cancelling never deletes: the partial stays for its 6 h and the same file resumes. Received bytes are reported at most four times a second and drive the "Receiving from your Mac" notification and the Mac's receiving card, both with Cancel. A partial is listed under **Incomplete** in both Files screens (name, bytes held of the total) and can be removed there, except while a transfer, on either path, is writing it. The phone takes the name from its register; the Mac writes a sidecar `<id>.json` next to `<id>.qpart` (name, folder, size, mtime), which goes whenever the `.qpart` goes. Android drops an app's notification updates beyond about five a second without a word, so the "Saved from your Mac" count is posted at most once a second and the last count always gets through (`LatestOnly`), and Files-screen progress events share one gate per batch (`ProgressGate`).

**Privacy.** Only the LAN, only a pinned certificate, a single-use token; log lines are fixed sentences (§10 —
the address, port, fingerprint, token and session id never appear in a log, and the sanitizer has shape rules for the
last two as a second defence); the Diagnostics report carries a "QUIC data plane" section of availability, session
state and RTT / loss / congestion numbers only. Honest caveat: the RTT is quinn's smoothed value on a mostly idle
link — it read 76–81 ms where `ping` said 19–32 ms — so it is not a ping.

**Tests.** Shared vectors (`protocol-vectors/quic-control.json`, run by Swift, Kotlin and, for the ALPN and channels,
Rust); pure rule engines on both sides with an injected clock (`QuicSession`, `QuicHandshake`, `QuicGate`, `PeerCaps`);
the real Mac listener against the real Rust client over localhost (`mac/scripts/quic-it.sh`); a phone debug build
against a Mac Debug build (`mobile/scripts/quic-device-test.sh`). Two Network.framework behaviours cost time and are
recorded in `mac/CLAUDE.md`: a datagram arriving with no datagram flow attached shows up as a *connection* with
stream id 0 (told apart only by `usableDatagramFrameSize > 0`), and `group.cancel()` alone does not release the
connection's UDP socket while the peer stays connected (streams and the datagram flow are cancelled first).

### 5.7 The phone's screen on the Mac

> **Status.** Built (Phase 3, stages 3.1 to 3.8), **in debug builds only** until it is opened to everyone (the list is in the plan, after stage 3.10): a release build of the Mac app shows
> "Soon" and the phone's answers `unsupported`. Watching only. It runs over the session of §5.6, on the LAN-direct link (§5.1, the phone's own hotspot
> included) and never over the relay. The per-component detail is in `mac/CLAUDE.md` (`Quic/Cast…`, `Quic/Video…`) and `mobile/CLAUDE.md` (`quic/`).

**1. Asking and agreeing (stages 3.1, 3.2).** Nothing is captured before the phone's user has said yes, and every sharing asks again:

1. *Cast Screen* on the Mac sends `q.req` with kind `cast` and a wish for the picture (codecs, size, frame rate).
2. The phone shows a notification: Android does not let an app that is not in front open a window by itself. **Decline**, swiping it away and 60 s without an
   answer are all a no.
3. A tap opens Android's own consent window (`CastConsentActivity`). Only its yes starts `CaptureService`, a foreground service of type `mediaProjection`.
4. Once the capture really runs, the phone sends `q.accept`, the Mac offers a session, the phone connects, and only then the encoder starts (`CastPrompt`).

Neither outlives the other: the session's end stops the capture, and the capture's end (Android's stop button, the screen going off, a lock) ends the session.
`CaptureService` is separate from `ClipForegroundService` on purpose: a capture cannot come back by itself after a kill, because its consent is used up, and
nothing that goes wrong in it may take the clipboard or a file down. While it runs the phone's screen dims but stays on.

**Lines on the session stream.** One line of text each; a line a side does not know is ignored.

| Line | Who writes it | Meaning | Pinned by |
|---|---|---|---|
| `OK` / `NO` | Mac | the token was right, or not | `quic-it.sh` |
| `END` | Mac | the session is over (the phone sends `q.end` and closes) | `quic-it.sh` |
| `KEY` | Mac | a whole frame is needed: one is missing, decoding failed, or the screen is being copied | `quic-it.sh` |
| `WISH {…}` | Mac | other settings while the picture is shown; the fields of the `q.req` | `wish` vectors |
| `STATE {…}` | phone | `visible`: the shared app left the screen or came back; `end`: why it is about to end | `cast_state` vectors |

**2. The picture's way (stages 3.3, 3.4).** `ScreenEncoder` lets Android draw the screen into a hardware encoder; `VideoSender` hands every frame to the Rust core. Every encoded frame has a unidirectional stream of its own, so a lost
packet holds up one frame and not the ones after it: channel `0x02` ‖ flags `u8` (bit 0 = key frame) ‖ frame number `u32` ‖ `pts_us` `u64` (the phone's monotonic
clock) ‖ length `u32` ‖ for a key frame codec `u8`, width `u16`, height `u16` ‖ the Annex-B data; big-endian, at most 8 MiB. Every key frame names its picture's
size, so turning the phone needs no message that could race the frames it is about. The header is written by Rust (`video.rs`) and read by Swift
(`VideoStream.swift`), both pinned by the `video` vectors.
*The picture jumps rather than lags:* when the oldest frame the Mac has not acknowledged is more than 250 ms old, the phone resets the frames on their way, leaves out
everything up to the next key frame and asks its encoder for one (`DropPolicy`). Frames left out still take a number, so the Mac sees the gap. While a key frame is
on its way no other is asked for. (150, 200 and 250 ms were measured side by side: with 250 a link that only pauses loses nothing.) What is already inside the network when it slows down cannot be taken back and arrives late.
*On the Mac* `VideoReceiver` hands the frames on in order; a gap that stays open for 100 ms makes it write `KEY` on the session stream (again every 500 ms), and
either the missing frame or a key frame ends the wait. Priorities on the phone: session lines, then frames (the older first), then files. Network.framework grants no
new stream credit by itself, so `StreamCredit` renews it as frames finish; if the Mac lets no stream begin for 2 s the phone ends the session (`NoCredit`) instead of
showing a frozen picture.

**3. Quality that follows the network (stage 3.5).** `RateController` (`rate.rs`) says twice a second how the encoder should work, between what the user allows and the
least that still makes a picture: 1080 at 60 from 12 to 5 Mbit/s, 1080 at 30 from 5 to 3, 720 at 30 from 3 to 0.6. It tells two kinds of slow apart. A link that is
too *narrow* delivers less than the encoder makes; one that *pauses* (a busy 2.4 GHz Wi-Fi) delivers everything a little later, and a smaller picture would not help.
So a cut needs trouble (a fifth of the bytes missing over 1.5 s, or the median frame 65 ms slower than in calm times; 25 of them because QUIC may keep an
acknowledgement back that long) **and** that even the quick quarter of the frames had to wait; trouble that lasts 3 s is enough by itself. How far to cut is measured
from frames that waited for the one before. Nothing is cut while the queue is emptying. The rate rises again by 4 % a tick, crawls for ten seconds near the rate where it
last failed, and waits longer (2 to 16 s) after each climb that failed. A climb that ends in frames left out is taken back at once, before the encoder makes the key
frame that is needed then: a key frame is about twelve times as large as the others, and that one would not fit either. For the same reason `DropPolicy` gives a key
frame 800 ms and lets the frames behind it have their 250 ms after it, and the connection starts with a window of 256 KB instead of 14.
Kotlin changes only the running encoder's bitrate when that is all (`PARAMETER_KEY_VIDEO_BITRATE`); another size or frame rate needs a new encoder (about 0.1 s).
The user's choices (Mac Settings ▸ Screen) travel in the `q.req` and, while the picture is shown, as the line `WISH {…}` with the same fields (`wish` vectors). With
`adapt` they are the most, without it they are used as they are and a slow link makes the picture jump. On a link of 3 Mbit/s the controller loses less than 1 frame in a
hundred where a fixed 12 Mbit/s loses 9 in ten (`tests/rate.rs`, over a real connection through a narrowed relay).

**4. The window on the Mac (stage 3.6).** macOS decodes in hardware inside the layer that shows the picture (`AVSampleBufferDisplayLayer`), fed from a queue of its own, so
a busy user interface holds nothing up. The phone writes Annex-B (start codes); `VideoUnits` rewrites each frame with lengths instead and takes the parameter sets of
every key frame for the format. The Mac asks for HEVC first where it decodes it in hardware (1.9 ms a frame on an Apple silicon Mac, H.264 2.4 ms), then H.264. *Frames arrive unevenly and are shown evenly:* the encoder and the Wi-Fi hold some back by 10 to 30 ms, and shown as they come one picture stays for two refreshes
and the next is never seen (14.5 a second, counted on the screen; the picture looks restless although nothing is missing). `FramePacer` lets every frame wait until 95 in
100 would have been there, for at most 34 ms, and gives it a refresh of its own (1.3 a second never seen, about 15 ms later; with a real phone on its own hotspot 10.7 a second became 2.0, 17 ms later). A link that pauses for longer shows the
pause; the picture does not stay behind afterwards. When decoding fails nothing
can be shown before the next key frame, so `CastPicture` asks for one (`KEY`) and waits. The window has the shape of the phone's screen and turns with it, from the size
in the key frame's header. The copied screen goes to the Mac's clipboard and is not sent back to the phone. Closing the window ends the session, because a screen that is shared and not seen would be wrong. Watching only: no touch and no key goes to the phone.

**5. One app instead of the whole screen, and what can go wrong (stage 3.7).** From Android 14 on the phone's consent window offers both, and the
user picks there. A shared app's picture has the size of its window and no status bar or notifications. While it is not on the phone's screen the sharing goes on
and the phone says so with a line on the session stream, `STATE {"visible":false}`; which app it is, is never said. The same line explains an end that is not the user's own
stop (`STATE {"end":"screen_off"}` or `"failed"`, `cast_state` vectors), 200 ms before the session closes, because closing throws away what is still on its way.
An encoder that fails is set up anew within the same consent, three times in 30 s at most (`EncoderRetry`). An app that forbids capturing (`FLAG_SECURE`) arrives black:
that is Android's doing and the phone is not told, so the Mac looks at the picture itself and offers an explanation after two seconds of black (`BlackPicture`).

**6. Asking a phone that sleeps (stage 3.8).** The request travels over the LAN link that `ClipForegroundService` holds, without any push service. Measured on a Galaxy
S24 Ultra (Android 17): the notification was there 0.6 s after the Mac asked while the phone slept lightly, unplugged, and after 0.2 to 0.3 s in deep Doze forced over
USB, with and without the exemption from battery optimisation; the link never broke. Hours of real deep sleep without a cable were not measured. Should the link be
gone by then, the Mac says "Needs your phone on the same Wi-Fi." although the phone lies next to it.

**Trying it.** `mobile/scripts/quic-device-test.sh cast…` against a Mac Debug build; the scenarios, and how often each needs a yes on the phone, are listed in
`mobile/CLAUDE.md`. `mac/scripts/quic-it.sh` runs the frames and the session lines over localhost without a phone.

---

## 6. Clipboard sync — end to end

**Phone → Mac (copy on Android):**

1. The user copies. The system fires `dispatchPrimaryClipChanged` into `ClipboardAgent`'s
   proxy binder.
2. The agent reads the clip and emits `{"type":"clip", …}` over localhost to `ClipBridge`.
3. `ClipForegroundService.ingestClip(text, ts, DAEMON)` checks it isn't the echo of its own
   write, records history, and calls `ConnectionManager.sendClip`.
4. `ClipCodec.encode` **encrypts** (ChaCha20-Poly1305) → `{ t:"clip", nonce, ct }` → relay → Mac.
5. The Mac **decrypts** `ct`, stamps `lastChangeCount`, and writes `NSPasteboard`.

Steps 1–2 are the **only** part that needs ADB, and they're the only reason the shell daemon
exists. When it's gone, steps 3–5 are reached through a manual source instead — `ClipSource.MANUAL`,
from either `ProcessTextActivity` (the text-selection toolbar entry; the text arrives in
`EXTRA_PROCESS_TEXT`, so the clipboard is never touched and no focus is needed) or
`ClipboardReadActivity` (the sticky notification's "Send clipboard" action; a real translucent
window so `clipboardAccessAllowed`'s `isUidFocused` check passes, read in `onWindowFocusChanged`).
Both hand off via `ClipForegroundService.submitClip`, so **`ingestClip` is the single funnel**
every capture path goes through and no source can skip echo suppression or the history.

**Mac → Phone (copy on macOS):**

1. `PasteboardWatcher` poll sees a new `changeCount`, reads the string.
2. `RelayClient.sendClip` → `{ t:"clip", … }` → relay → phone.
3. `writeRemoteText` stamps the text into the recent-writes map, then `putOnClipboard` writes
   it: through the bridge → the daemon's `setPrimaryClip` while the bridge is up, else **directly**
   via `ClipboardManager.setPrimaryClip`. Background clipboard *writes* are allowed — only reads
   are focus-gated — which is the same property `applyFile` already relied on for images. Before
   that fallback existed, a dead daemon made this whole direction a silent no-op while the log
   still claimed success, so ADB dying took Mac→phone down with it despite it never needing ADB.
   The two paths log distinctly (`clip -> clipboard via daemon` / `... direct`) so the direct one
   can be confirmed on-device and the daemon branch eventually dropped.
   On the daemon path the agent's resulting change event is swallowed via `lastSeen`, and the
   service's own `onClip` is swallowed by the recent-writes stamp — **double echo suppression**
   because the write traverses two echo-producing boundaries.

Loop prevention is **per-boundary echo stamping** (not the version-vector/seq scheme sketched
in `workflow.md` — the implementation uses the simpler stamp because the relay never echoes to
the sender, so only local write-backs need suppressing).

---

## 7. Remote lock — end to end

1. The user taps **Lock Mac** on the phone's Home screen.
2. JS calls `SelfAdb.sendCommand("lock")` → the active link's `sendCmd` **encrypts** the action
   (`ClipCodec`, ChaCha20-Poly1305) → `{ t:"cmd", nonce, ct }`.
3. The relay (or, on the LAN, the Mac directly) forwards it verbatim to the `mac` peer.
4. The Mac **decrypts** `ct` and routes `cmd("lock")` to `ScreenLock.lock()`; a frame that fails
   to authenticate (forged / wrong key) is dropped.

The lock path is intentionally kept **off the clipboard path**: no clipboard gate (the Mac's
*Send copies to Android*, for instance) affects it. Because the action is opaque ciphertext end to end, adding new remote commands
is a client-only change.

---

## 8. Proximity auto-lock — fully local

The phone advertises a BLE presence beacon; the Mac is the BLE **central** that scans for it
and locks when it fades. No relay, no internet.

### Shared beacon identity

Both sides derive the same 128-bit service UUID from the pairing `room`, so only *your* phone
matches and the UUID rotates automatically on unpair:

```
serviceUUID = first 16 bytes of SHA-256(utf8(room))   // big-endian → UUID(msb, lsb)
```

This derivation is byte-identical in `BleAdvertiser.serviceUuid` (Kotlin) and
`ProximityConfig.serviceUUID` (Swift) — that's the contract that makes the two sides find each
other with no extra pairing step.

### The Mac's decision logic (`ProximityMonitor.swift`)

- Scans **filtered to the derived UUID** with duplicates allowed, so every advertisement
  yields a fresh RSSI sample.
- Raw RSSI is noisy, so it's smoothed with an **EMA** (`alpha = 0.4`). Presence is re-evaluated
  every **2.5 s**.
- **Sensitivity** maps to an RSSI cutoff: Near `-68`, Balanced `-76`, Far `-83` dBm
  (calibrated on real hardware — same table ≈ −65/−68, adjacent room w/ door closed ≈ −77/−80).
- A reading at/above the cutoff refreshes `lastStrong` **and arms** the monitor. The Mac only
  locks if it has *previously* seen the phone strong (so leaving is a real departure, not a
  cold start).
- It locks when the phone hasn't been strong for the whole **grace window** (10/20/30/60 s,
  floored at 10 s to avoid RSSI-noise false locks). Crucially, refreshing on *signal strength*
  rather than mere packet receipt means walking to another room — still faintly in range but
  weak — counts as leaving.
- **Fails secure:** if the phone vanishes entirely, the timer ages out and it locks.
- **Distance display (both ends):** the same smoothed reading also feeds a UI label. The Mac shows
  it directly in the dashboard identity row (`ProximityMonitor.distanceText`). For the phone — which
  only *advertises* and so can't measure RSSI itself (RSSI is read by the receiver) — the Mac
  **forwards** its reading inside the `stat` frame (`prox`/`rssi`, throttled to ≥2 dBm moves or a
  bucket flip); `useMacDistance` renders it on Home. No Mac advertiser / phone scanner is needed:
  the phone↔Mac distance is the same number whichever end measures it. Gated on auto-lock being on
  (that's what runs the scan), so distance is hidden when the feature is off.

macOS has no API to auto-*unlock*, so this is lock-only by design.

---

## 9. Pairing & key management

The **Mac is the pairing initiator**. On first launch (`PairingStore.loadOrCreate`) it
generates:

- `room` — base64 of 32 random bytes; the relay bearer / room id.
- `key` — base64 of 32 random bytes; the E2E secret the `ClipCodec` (ChaCha20-Poly1305) keys on.

Both are stored in the macOS **Keychain** (generic-password item). The Mac shows a **v3** QR
encoding `{"v":3,"room":"…","key":"…","name":"<computer name>","host":"…","port":…,
"secure":true,"token":"…","lport":53124,"lan":true}` via CoreImage's `CIQRCodeGenerator`
(`Pairing.swift`) — it carries the pairing, the relay endpoint + password, *and* the LAN-direct
parameters (§5.1), so one scan fully configures the phone. (Older v1/v2 QRs are still accepted; a v1
has no server fields, so the phone then keeps its existing server config.)

The phone scans it with `expo-camera`, validates it (`parsePairingQR`; v1, v2 and v3 are accepted), and
stores the pairing plus the server config in two **`expo-secure-store`** entries (Android Keystore-backed). The
derived URL (`ws(s)://host:port/ws`) + token + room/key are then pushed into the native service
via `setRelay` (relay URL + token + room/key + the LAN host/port), which persists them to `SharedPreferences` so the `START_STICKY` service can
reconnect without JS.

**Unpair** on the Mac deletes the Keychain item, mints a fresh room/key, and reconnects into
the new (empty) room — leaving the old phone stranded in the abandoned room. The rotated room
also rotates the BLE UUID, so proximity stops matching the old device automatically.

> Note there are **two distinct pairings**: the phone↔Mac *relay* pairing (room/key, above)
> and the phone↔adbd *self-ADB* pairing (RSA key + cert in the app's `filesDir`, §3.1). They
> are independent and fail independently.

---

## 10. Security model & current limitations

**What holds today:**

- **End-to-end encrypted clipboard.** `clip` payloads are sealed with **ChaCha20-Poly1305**
  (RFC 8439), keyed by the 32-byte pairing secret — `CryptoKit.ChaChaPoly` on the Mac,
  `javax.crypto "ChaCha20-Poly1305"` on Android (no third-party crypto deps). A fresh random
  12-byte nonce per message; the relay sees only `nonce` + ciphertext. **Fails closed:** a
  tampered or wrong-key frame fails the Poly1305 tag and is dropped, never written to a clipboard.
- **Replay protection + type binding (v2 envelope).** Every frame binds its wire type as AEAD
  **AAD** (`utf8("clip"|"cmd"|"stat"|"note"|"sms"|"file")`) — a captured ciphertext can't be relabeled
  to another frame type — and the plaintext is prefixed with an **8-byte big-endian
  epoch-milliseconds timestamp**. Receivers reject frames outside a **±120 s freshness window**
  and keep a **seen-nonce cache** within the window, so a captured frame (e.g. a `cmd:lock`)
  can't be replayed at all. The envelope is a **byte-exact cross-language contract** between
  `ClipCodec.swift` and `ClipCodec.kt` — change both together (cross-verified via Node/JVM/
  CryptoKit test vectors). Legacy v1 (no AAD, raw payload) is **no longer accepted** on either
  end: a v1 frame carried no freshness and was replayable indefinitely. A peer running a
  pre-v2 build fails closed (its frames are dropped) — update both apps together.
- The relay is a dumb pipe: it never stores content and never parses `nonce`/`ct`.
- `roomId` is an unguessable 256-bit bearer; the **operator-defined relay password**
  (`RELAY_AUTH_TOKEN`) is a second gate so strangers can't even open sockets. It is no longer
  baked into the build — the Mac operator sets it and it rides in the pairing QR (acceptable,
  since the QR already carries the more-sensitive E2E key) or is typed into the app. Per-room
  cap of 2, rate limiting, and payload caps limit abuse.
- Secrets live in the platform secure stores (Keychain / Keystore-backed SecureStore).
- Proximity is BLE-only and never touches the network.
- Remote lock uses no entitlement and can't *unlock*.
- **Everything a peer sends is validated before it touches the disk or the UI.** A received file name is
  reduced to a safe last path component (`sanitize`), a folder path is sanitised by twin functions
  pinned by shared vectors (no `..`, no separators, bounded depth/length — §5.4), sizes and chunk lengths are capped on the WebSocket path (1 GiB, ≤ one chunk), a
  QUIC file must fit the free space and be exactly as long as it said, the transfer id never becomes a path (it is part of a
  file name only after being reduced to safe characters or, over QUIC, checked to be 8 hex digits), and a received file is never overwritten. The shell daemon refuses to read a clipboard-image URI its setter couldn't read
  itself (confused-deputy guard, §3.4).
- **Android logs carry no user data — enforced twice, and nothing is sent automatically.** The relay has its
  own rule (room-id prefix + ciphertext length only); this is the phone's. (1) *At the source:* a
  `ClipBus.log` / daemon `log` / Logs-screen `append` call logs lengths, counts, states and exception
  *class* names — never clipboard text, file names, hosts/IPs, package names, URIs/paths or the pairing
  secrets. `mobile/scripts/check-log-privacy.mjs` (chained after `expo lint`) fails the build on an
  interpolated `text`/`name`/`url`/`host`/`pkg`/`uri`/…, also when a Kotlin helper of the same file builds the text; a reviewed exception carries a
  `// log-privacy: ok — <reason>` comment. `e.message` stays allowed (free text, so (2) cleans it), except in the two socket
  clients: there it names the Mac or the relay, so `LinkError` logs the class plus errno, HTTP status or "timeout". The QUIC data plane's
  values — peer address, port, certificate fingerprint, session token, session id, and the offer object that
  carries them all — are forbidden names too (`QUIC_FORBIDDEN`: `tok`, `fp`, `port`, `sid`, `offer`, …), in Kotlin
  and TypeScript only (the Java daemon has no QUIC); the Mac's twin is `QuicLogPrivacyTests`, which reads the
  `Quic/` sources and rejects an interpolated or secret-named log call. Both check **names, not values**, which
  is why (2) also has explicit shape rules for a 64-hex fingerprint and a UUID session id.
  (2) *At the boundary:* Logs, Daemon Log and the Diagnostics report draw and share
  `src/features/diagnostics/sanitize.ts` output — idempotent patterns for clipboard lines, file names,
  URLs/IPs/hosts, content URIs and paths, packages, e-mail/phone/tokens, plus the runtime-known Mac and
  phone names, relay host and pairing secrets. It is best-effort (a bare word can't be recognised), which
  is why the source rule exists and why **Settings ▸ Send diagnostics** previews exactly the text that
  Share sends. Only a `__DEV__` build draws the raw log, and Share is sanitized even there. The report
  also carries `ApplicationExitInfo` (`getExitReasons`) — the OS's own record of why it ended the app's
  process, the one direct evidence of the silent One UI / lmkd kills (issues #29–#31). There is no
  telemetry and no automatic upload; the report goes nowhere until the person taps Share or opens the
  pre-filled GitHub issue (summary only, sent as the form's `summary` field id *and* as `body=`: the GitHub Android app ignores form fields and reads only `body=`).
- **Updates are signed.** The Mac's Sparkle appcast entries carry an EdDSA signature
  (`SUPublicEDKey` in `Info.plist`; the private half lives in the release machine's login Keychain), and
  the Mac app itself is Developer-ID signed and notarized. The Android app downloads a newer APK from the
  GitHub release over HTTPS and checks it **before** offering it: the SHA-256 GitHub reports for the asset,
  the same package name, a higher `versionCode`, and a signing certificate shared with the installed app
  (Android enforces the signature again at install). It never installs by itself: the system installer
  asks the user (§3.9). The trust anchor is the release signing key — if the keystore changes, installed
  apps can no longer update in place.

**What does NOT hold yet (be explicit about this):**

- 🟡 **Static key.** The pairing key is long-lived (rotates only on re-pair). The v2 envelope
  above closes the replay/relabel hole — and with v1 acceptance now removed from both codecs,
  legacy-format frames are rejected outright — but a leaked key still decrypts everything
  until the user re-pairs.
- 🟢 **Transport supports `wss`.** A per-server `secure` flag selects `wss://` vs `ws://`:
  point the app at a domain behind a TLS-terminating reverse proxy (Let's Encrypt) and toggle
  TLS on. `ws://` remains available for a trusted LAN. The relay password still benefits from the
  TLS tunnel; **`cmd` is now E2E-encrypted (AEAD) regardless of transport**, so a forged or
  replayed command fails the Poly1305 tag and is dropped even on plaintext `ws://`. The same
  holds for `stat` telemetry, `note` mirrored notifications, `sms` messages and replies, and `file`
  clipboard images and files — opaque ciphertext on every transport.
- 🟢 **LAN-direct needs no relay or TLS to stay confidential.** In relay-less LAN mode (§5.1)
  the transport is plain `ws://`, but `clip`/`cmd`/`stat`/`note`/`sms`/`file` remain ChaCha20-Poly1305-encrypted
  and the socket is gated by an HMAC challenge-response over the pairing key — so a stranger on the LAN
  can neither read traffic nor occupy the peer slot. The unencrypted `room`/`rid` it could
  observe are non-secret routing ids. The same holds on the phone's own hotspot, and without Wi-Fi the phone dials the Mac's private
  address only inside a network of its own, never into the mobile operator's (§5.1).
- 🟢 **No secrets baked into the build.** The relay address, password, and TLS setting are
  configured at runtime (Mac **Settings ▸ Relay Server** → `UserDefaults`/Keychain; phone **Settings →
  Relay server** / pairing QR → SecureStore). Only `server/.env` holds the server's
  `RELAY_AUTH_TOKEN`. Rotating the password means updating `server/.env` and re-scanning the QR
  (or re-entering it in the app); nothing sensitive sits in tracked source.
- 🟢 **The Mac's `linktomac://send` URL names no file.** Anything — a local app, a web page — can open a URL,
  and the scheme used to take `?path=`, so it could make the Mac send any readable file to the paired
  phone (never anywhere else, but a surprise on it). The URL now carries only an unguessable id; the path
  lives in a one-shot record the Share extension writes into its own sandbox container (`ShareHandoff`, §4),
  which a web page or sandboxed app can't write, and the retired `path=` form is ignored. What remains: an
  unsandboxed process running as the same user can still plant a record — but it could already read every
  file the old URL exposed. Verify end to end on a Developer-ID build (the extension doesn't run ad-hoc).
- 🟡 **Mac release signing is new.** Releases are Developer ID signed + notarized (`build-release.sh`);
  releases up to 0.11.0 were ad-hoc (right-click → Open, and no Share extension). Signing, notarization,
  stapling, Gatekeeper and the Finder Share extension are verified on a real build. **Still unverified
  under the hardened runtime:** the private `SACLockScreenImmediate` `dlopen`, BLE proximity (needs the
  `com.apple.security.device.bluetooth` entitlement in `Resources/LinkToMac.entitlements`), and the
  LAN server — re-check these from a notarized build.
- 🟠 **Wireless Debugging is a device-wide loosening.** Any client on the network holding an
  authorized key can reach adbd. Mitigation here is that it's your own device and the only
  trusted key lives in the app; the app turns Wireless Debugging back *off* after deploying.

---

## 11. Lifecycle & resilience

| Failure | What happens |
|---|---|
| App swiped away | Foreground service + detached daemon keep syncing; JS callbacks just detach |
| Service killed by OS | `START_STICKY` restarts it; it re-reads `SharedPreferences` and reconnects with no JS |
| Daemon killed by lmkd/One UI (no reboot) | The shell-UID supervisor loop respawns it in ~3 s with the same port + secret — no ADB, no Wi-Fi, no JS (§3.3, issue #31) |
| Relay WS drops | Both clients reconnect with exponential backoff (cap 30 s) |
| The phone's hotspot goes off with the Mac on it | The phone stops dialling the Mac's address and goes to the relay at once; within 10 s of the hotspot being on again it looks for the Mac there (§5.1) |
| Phone reboot | Wireless Debugging usually off → app self-enables it (if it holds `WRITE_SECURE_SETTINGS`), mDNS-reconnects, relaunches the daemon, turns WD back off |
| adbd forgot the key (Samsung) | `connect` throws `AdbPairingRequiredException` → routed to `need-pair` for a fresh code |
| Mac sleep/wake | `URLSession` task fails (or the 50 s no-inbound-frame timeout fires on a half-open socket) → generation-guarded reconnect |
| A file transfer is interrupted (link drop, cancel, a timeout) | The sender fails that file — at once on a nack, a lost link or a cancel, after 30 s of unacked chunks otherwise. The receiver keeps the partial (10 min on the WebSocket path, 6 h over QUIC); sending the same file again **resumes** (§5.4). A QUIC file that loses the LAN goes on by itself: over the relay up to 1 GiB, above that when the LAN is back (§5.6) |
| Phone service killed mid-transfer | `START_STICKY` restarts it; the Files-screen row that was `active` is shown as "Interrupted"; the Mac keeps its partial for a resume. A file the phone was *receiving* over QUIC resumes after the restart when it is sent again; over the WebSocket path it starts over |
| Mac app quit mid-transfer | The phone keeps its partial (10 min on the WebSocket path, 6 h over QUIC); re-dropping the file resumes it. A file the Mac was *receiving* over QUIC resumes after the restart when it is sent again |
| An update is out | Mac: Sparkle checks the appcast; Android: the foreground service checks the GitHub latest release every 6 h, downloads + verifies the APK and posts "Update ready — tap to install" (§3.9); an OTA JS update installs in place via `expo-updates` |
| The app was just updated (Android) | The process is replaced and nothing restarts the service by itself → `PackageReplacedReceiver` restarts `ClipForegroundService` and forgets the installed update |
| Mac crash | `SMAppService` login item relaunches at next login |

---

## 12. Build & run

Only the **relay** keeps a secret file; the Mac and phone are configured at runtime, so a
fresh checkout builds and runs with nothing to fill in — you just enter the server in the app.

| Component | Config | Where |
|---|---|---|
| Relay | `server/.env` (gitignored, from `server/.env.example`) | `RELAY_AUTH_TOKEN` (the relay password, `openssl rand -hex 32`), `HOST`, `PORT` |
| Mac | **Settings ▸ Relay Server** (dashboard) | host/port/TLS in `UserDefaults`, password in Keychain (`ServerSettings.swift`) |
| Android | **Settings → Relay server**, or the pairing QR | `ServerConfig` in SecureStore (`server-config.ts`) |

The Mac embeds its endpoint + password in the pairing QR, so scanning it configures the phone
in one step. The relay's `RELAY_AUTH_TOKEN` must match the password you set on the Mac/phone.

| Component | Command |
|---|---|
| Relay | `cd server && cp .env.example .env && npm install && npm run dev` (or `docker compose up -d`); `npm run typecheck`; `npm run smoke` (against a running dev server) |
| Mac | `cd mac && xcodegen generate && open LinkToMac.xcodeproj` → Run, then set **Settings ▸ Relay Server** (the `.xcodeproj` is generated and gitignored) |
| Mac tests | `cd mac && xcodegen generate && xcodebuild -project LinkToMac.xcodeproj -scheme LinkToMac -destination 'platform=macOS' test` (swift-testing, no host app) |
| Android (dev) | `cd mobile && bun install && bun run android` — builds the **`.dev`** variant (own app id, own daemon port 53125) so it coexists with a release install; custom native module → **no Expo Go** |
| Android tests | `cd mobile/android && ./gradlew :selfadb:testDebugUnitTest` (JUnit + the real `org.json`; first run needs network); `cd mobile && npx tsc --noEmit && npx expo lint` |
| Clipboard agent | rebuild dex with `native-src/clipboard-agent/build-dex.sh` only if `ClipboardAgent.java` changes |
| QUIC core (Rust) | `cd mobile/native-src/quic-core && cargo test && cargo clippy --all-targets -- -D warnings`; `./build-so.sh` (cargo-ndk, arm64-v8a) writes the **gitignored** `libquic_core.so` into the module — rebuild it when `quic-core` changes and **always before a release** (a build without it still works but has no QUIC) |
| QUIC integration | `mac/scripts/quic-it.sh` (the real Mac listener against the Rust client over localhost; `--release` proves the debug echo code is not in a Release binary); `mobile/scripts/quic-device-test.sh basic\|link\|relay\|macasked\|status\|oldmac\|all` (a phone debug build against a Mac Debug build; header lists the setup) |

There is no CI: `protocol-vectors/` (run by both the Swift and the Kotlin suite), the Mac and Android
test suites, `tsc` and `expo lint` are run by hand before a change merges. The cross-language contracts
(`ClipCodec`, `FileFrame`, the BLE UUID, `dir` sanitising) are the reason both test suites exist.

**Releasing.** One GitHub release carries both apps. Bump `MARKETING_VERSION` and
`CURRENT_PROJECT_VERSION` in `mac/project.yml` (Sparkle decides "is there an update?" by the build number)
and `VERSION` in `mobile/app.config.ts` (the Android `versionCode` is `YYMMDDNNN` from the build date —
set `BUILD_NUMBER=2` for a second build the same day, or the new APK has the same `versionCode`). Write
`release-notes/v<version>.md` (it becomes the release body; the publish script refuses without it). Build
the APK with `eas build --platform android --profile preview --local` (the `preview` profile *is* the
public release channel). `cd mac && ./scripts/build-release.sh --publish` builds the universal DMG,
EdDSA-signs it, writes the appcast and creates the GitHub release; then attach the APK
(`gh release upload`) — **exactly one `.apk` asset**: the in-app updater takes the first one it finds, and
GitHub's `digest` for that asset is what it verifies the download against. The release must stay signed
with the same keystore, or phones can't update in place. **A pre-release** is the same with a suffix in both versions (`0.14.0-beta.1`): the script then marks the GitHub release as a
pre-release, which keeps it out of `releases/latest`, the one place both updaters look (Sparkle's appcast and the phone's `AppUpdater`). The build
number still has to go up, and the final version needs a higher one again. **The APK needs `libquic_core.so`,** which is not in git and which EAS
would therefore leave out: the `eas-build-post-install` hook in `mobile/package.json` builds it from source inside the EAS build (Rust, `cargo-ndk`
and the NDK must be installed), and Gradle fails a release build without it (`-PallowNoQuic` overrides). Native changes mean a new APK — a JS-only change could go out as an EAS Update on
the same `runtimeVersion`, but nothing that touches `modules/selfadb` can.

First run: enter your relay in the Mac's **Settings ▸ Relay Server** (or stay LAN-only), show the pairing QR, scan it on
the phone (the QR carries the server config, so the phone is configured in one scan), then open
Android's *Pair device with pairing code* dialog and enter the 6-digit code once.

---

## 13. Scope & roadmap

v1 links **one phone and one Mac**. Implemented:

- **Clipboard** — two-way text (end-to-end encrypted with ChaCha20-Poly1305) and **bidirectional
  images** (`file`; §5.4 — auto-fitted under the 1 MiB frame cap, applied on the phone as a FileProvider
  content URI, read on the phone by the shell daemon via a system Context).
- **Files and folders, both ways** (`file`; §5.4) — chunked, windowed, acked, with honest receipts,
  **resume**, a 1 GiB per-file cap on the WebSocket path (none over QUIC on the direct link, §5.6), folders that keep their structure, and cancel. Phone → Mac comes from
  the system share sheet ("Send to Clipboard" for images, "Send as a File" for anything, several at once),
  from the phone's **Files screen** (send files, send a folder, a persisted history, retry), and lands in
  the folder chosen under the Mac's Settings ▸ Files. Mac → phone comes from dropping files and/or folders
  on the dashboard window or the menu-bar icon (one bar, one summary), and lands in the phone's
  `Downloads/Link to Mac`.
- **Remote lock**, **proximity auto-lock** (with the live BLE distance on both dashboards).
- **Relay-less LAN-direct** mode (§5.1) — auto-preferred over the relay on the same Wi-Fi and on the phone's own Mobile Hotspot.
- **Bidirectional telemetry** (`stat`: each side's battery, the phone's name, the Mac's BLE reading).
- **One-way notification mirroring** (`note`, phone → Mac; §5.2) as a native banner and the dashboard's
  Notifications tab.
- **Message (SMS) mirroring and replies** (`sms`; §5.3) — conversation threads in the Messages tab, and a
  reply composer for 1:1 threads that sends a real SMS from the phone.
- **Updates** — Sparkle on the Mac (Developer-ID signed, notarized). On Android, JS-only changes ship over
  the air (`expo-updates`); a new APK is **found and downloaded in the background by the app**, verified,
  and handed to the system installer with one tap (§3.9) — the first APK that contains the updater has to be
  installed by hand.
- **A native Material 3 UI** on Android (§3.10): every screen in Jetpack Compose, a theme/accent picker,
  native animations and a collapsing large title.

**Finder ▸ Share ▸ "Send to Phone"** works in Developer-ID builds; macOS (`amfid`) refuses to run an
*ad-hoc signed* app extension (`AppleMobileFileIntegrityError -423`), so older releases and `--adhoc`
builds don't have it. On the roadmap (`RoadMap.md`): FCM push-wake
for minimum idle battery, screen mirroring, and read-only access to the gallery and calls from the Mac.

---

## Appendix: file map

```
server/
  src/
    index.ts        HTTP+WS bootstrap, auth, per-conn wiring, shutdown
    relay.ts        room map, join + clip/cmd/stat/note/sms/file forwarding, backpressure
    protocol.ts     frame types + validation (mirrored by RelayProtocol.swift / RelayClient.kt)
    ratelimit.ts    sliding-window limiter
    heartbeat.ts    ws ping/pong reaper
    config.ts       env config
    logger.ts       pino logger (redacts the room id, never logs nonce/ct)
  scripts/smoke.ts  end-to-end check against a running dev server

protocol-vectors/   wire vectors BOTH codecs must pass (README.md explains the format)
  file-frame.json   the `file` frame plaintext: parse, encode, over-long header, malformed
  dir-sanitize.json how a peer-supplied folder path is made safe
  stat-media.json   the media fields of `stat` (now playing + controls)
  quic-control.json the QUIC control plane: q.* actions, channels, handshake, stat.caps, the gate (§5.6); the screen: video, wish, cast_state (§5.7)

mac/
  project.yml                    XcodeGen spec (app + share extension + LinkToMacTests); the .xcodeproj is generated
  scripts/build-release.sh       universal DMG + Sparkle appcast (+ --publish to GitHub)
  Sources/LinkToMac/
    LinkToMacApp.swift           @main + AppDelegate: owns the services, Sparkle, the dashboard window, linktomac:// URLs
    StatusItemController.swift   NSStatusItem + popover; the icon is a drag destination
    RelayClient.swift            the hub: relay WS, pasteboard + battery owners, inbound stat/note/sms/file, stores, outbound frames
    RelayProtocol.swift          ClientMessage/ServerMessage + the FileFrame codec
    LanServer.swift              LAN-direct WS server (NWListener) + Bonjour + HMAC handshake
    Config.swift / ServerSettings.swift   runtime relay endpoint (UserDefaults + Keychain)
    ClipCodec.swift              E2E encryption (ChaCha20-Poly1305 / CryptoKit; String + Data variants)
    PasteboardWatcher.swift      changeCount poll (text + image copies) + echo stamp
    ImagePrep.swift              fit a copied image under the frame cap
    BatteryMonitor.swift         IOKit power-source poll → outbound stat
    FileTransfer.swift           FileSender, AckWindow, FileBatchPlanner, BatchProgress, BurstCounter (Foundation only)
    FileDrop.swift               FileDropStore (download folder, safe save/move, sanitize) + FileInbox (disk-backed reassembly)
    FileDropZone.swift           the drop-to-send surface + .phoneFileDrop modifier
    MacNotifier.swift            native banners (foreground delegate, replace-by-identifier)
    ProximityMonitor.swift / ProximityConfig.swift   BLE central, RSSI → lock; UUID derivation
    ScreenLock.swift             SACLockScreenImmediate / CGSession
    Pairing.swift / PairingWindow.swift   room/key, Keychain, v3 QR
    LoginItem.swift              SMAppService auto-start
    MenuPanel.swift / DashboardWindow.swift / OverviewPage.swift / FilesPage.swift / FeaturePanel.swift / ClipHistoryScreen.swift   popover + dashboard
    SettingsWindow.swift / AppearanceSettings.swift / AboutView.swift   settings surfaces
    DashboardComponents.swift                           shared M3 components
  ShareExtension/                Finder ▸ Share ▸ "Send to Phone" (needs a Developer ID build to run; hands the path over via linktomac://)
  Sources/LinkToMac/Quic/        the QUIC data plane (§5.6): QuicControl (q.* actions, QuicChannel, QuicGate, QuicCaps/PeerCaps), QuicSession (rules, pure),
                                 QuicListener (NWListener glue + QuicServer driver), QuicService (wiring), QuicIdentity + DERWriter (Keychain identity,
                                 self-signed cert), DelayRateController (file-rate controller, not used by the app yet); files: FileTransportChoice,
                                 QuicFileStream (codec), QuicFileReceiver (rules), QuicFileInbox (.qpart files), QuicFileSender + QuicFileRoute +
                                 TokenBucket, CrossResume (one file across both paths); the phone's screen: CastController + CastStatus, VideoStream
                                 (frame header), VideoReceiver (order, key frame requests), CastSettings (Settings ▸ Screen), CastWindow + CastPicture +
                                 VideoUnits + CastGeometry + FramePacer + BlackPicture (the window), VideoMeter / VideoDecodeMeter (debug measurements)
  scripts/quic-it.sh             integration tests against the Rust client (+ --release check that the debug echo is absent)
  Tests/                         swift-testing: AckWindow, FileSender (resume), FileInbox, FileBatchPlanner, FileFrame, FileFrameVectors, BurstCounter,
                                 Quic* (control + caps vectors, session, identity, listener integration, log privacy), NowPlaying, DelayRateController

mobile/modules/selfadb/android/src/main/java/expo/modules/selfadb/
  SelfAdbModule.kt          Expo module: autoStart / pair / relay / proximity / SMS-permission / file-history APIs
  AdbManager.kt             libadb wrapper: pair/connect/discover/push/launch
  ClipboardAgent (java)     → built to assets/clipboard-agent.dex (captures text + images)
  ClipForegroundService.kt  START_STICKY host: bridge + connection + BLE + SMS mirror + the whole file pipeline
  ClipBridge.kt             localhost NDJSON client to the daemon
  ConnectionManager.kt      LAN-preferred / relay-fallback link arbiter (+ outbound queue)
  RelayClient.kt / LanClient.kt / LanDiscovery.kt   OkHttp WS to the relay / to the Mac; mDNS discovery
  LanHostBook.kt / LanTargets.kt   the Mac's known addresses in order / which of them may be dialled right now
  LocalReach.kt / LocalInterfaces.kt   is an address on a network of the phone's own, is its hotspot on (pure / reads the interfaces)
  ClipCodec.kt              E2E encryption (ChaCha20-Poly1305 / javax.crypto; String + ByteArray variants)
  FileFrame.kt              the file-frame codec (mirrors RelayProtocol.swift)
  SendItem.kt               what the pipeline sends + TransferId (deterministic id) + skipFully + ShareRef
  FileInbox.kt              chunk reassembly into a temp file + FileSink (MediaStore Downloads, name/dir sanitising)
  FolderWalker.kt           picked folder → files (DocTree interface + the SAF implementation)
  FileHistory.kt            the persisted Files-screen history (store + the app-wide object that emits onFileTransfer)
  ShareActivity.kt          share-sheet targets (Send to Clipboard / Send as a File, single or multiple)
  PickActivity.kt           system file / folder picker for the Files screen (persistent read grant)
  AppUpdate.kt              platform-free update logic: ReleaseInfo, UpdateRecord, version compare, release parsing, resume offset (JVM-tested)
  AppUpdater.kt             finds a newer GitHub release, downloads + verifies its APK in the background (§3.9)
  UpdateNotifier.kt         the download-progress and "Update ready" notifications
  InstallActivity.kt        hands the verified APK to the system installer (PackageInstaller session)
  PackageReplacedReceiver.kt  after an update: restart the foreground service, forget the installed update
  ProcessTextActivity.kt / ClipboardReadActivity.kt   the two ADB-free manual capture paths
  NotificationListener.kt   NotificationListenerService → note frames (skips both app variants)
  SmsMirror.kt              FGS-owned SMS reader/sender → sms frames
  BleAdvertiser.kt          BLE presence beacon
  ClipBus.kt                service ↔ module bridge + ring buffers + file-transfer and app-update events
  quic/                     the QUIC data plane (§5.6): QuicControl (q.* actions, gate, caps), QuicSession (rules, pure), QuicManager (host + link stats),
                            QuicCore (guarded JNI loader/facade), QuicSelfTest (debug echo check); files: FileTransportChoice, QuicFileStream (codec),
                            QuicFileReceiver (rules) + QuicFileInbound (glue) + PendingJournal (register) + MediaStorePending, QuicFileSender,
                            QuicFallback / CrossResume / WsBridge (one file across both paths), LanWait (files waiting for the LAN), LanDoubt (a side that vanished silently)
                            the phone's screen (§5.7): CastPrompt + CastConsentActivity (asking the user), CaptureService + CaptureStart (the foreground service),
                            ScreenEncoder + EncoderConfig (EncoderPlan) + EncoderRetry (the encoder), VideoSender (frames to the core), EncodeStats + EncodeMeter (debug)
  ProgressGate.kt / LatestOnly.kt   rate limits for Files-screen progress events and for the received-files notification
mobile/modules/selfadb/android/src/debug/…/QuicSelfTestReceiver.kt   debug variant only: lets adb start the echo self-test / read the status
mobile/modules/selfadb/android/src/debug/…   also debug only, for the screen: MotionActivity (a page to film), CaptureProbeActivity, VideoSynth (made-up frames)
mobile/modules/selfadb/android/src/test/…/   JUnit: FileFrameVectorTest, FileInboxTest, FileSinkTest, FolderWalkerTest, FileHistoryTest, AppUpdateTest

mobile/native-src/clipboard-agent/
  ClipboardAgent.java       the privileged daemon source
  build-dex.sh              javac → d8 → dex

mobile/native-src/quic-core/  Rust crate → libquic_core.so (gitignored; build-so.sh): client.rs (the phone's QUIC client), pin.rs (fingerprint pinning),
                              file.rs (the file stream: codec, send, receive), video.rs (frame header, DropPolicy), rate.rs (quality that follows the link), channel.rs / batch.rs / params.rs / error.rs, jni_api.rs (thin JNI); tests/ (in-process server, vectors, pin, Mac cert);
                              examples/ (echo_client, session_client — driven by the Mac's quic-it.sh; narrow_link — a slow network to stand in the way)
mobile/scripts/               check-log-privacy.mjs (+ test), quic-device-test.sh (on-device QUIC scenarios), build-brand-assets.mjs

mobile/src/
  app/                      Expo Router screens (all Compose): index (Home), files, settings, appearance, notifications,
                            notification-apps, clipboard-history, server-config, pair-mac, qr-scan, adb-setup, logs, daemon-logs, about
  features/selfadb/         use-clip-boot (capture state machine), use-permission-settings, use-daemon-heartbeat,
                            use-notification-app-filter, pair-screen, client (module re-export + event types)
  features/appearance/      appearance-store (SecureStore: mode + accent seed), appearance-context (resolves the palette once)
  features/files/           use-file-history (the Files screen's data)
  features/pairing/         pairing-store (SecureStore + QR parse), pairing-context, pair-scanner
  features/connection/      server-config (SecureStore relay endpoint), use-relay-status, use-relay-autostart, use-connection-status
  features/telemetry/       use-mac-battery, use-mac-distance, use-mac-stat
  features/clip-history/    use-clip-history
  features/updates/         check.ts (native probe via the module + OTA), use-app-update (sheet state, onAppUpdate), update-modal
  components/               the shared M3 vocabulary: m3 (palette, groups, tonal), m3-screen, rows, status-card, buttons, sheet,
                            confirm-sheet, icons, text, fit-text, log-view, booting, header-button;
                            motion (native animation tokens + Reveal/AnimatedSurface/SmoothProgress), collapsing-title
  constants/                theme (spacing, status colours), typography (font families)
  lib/                      text, haptics, async
```
