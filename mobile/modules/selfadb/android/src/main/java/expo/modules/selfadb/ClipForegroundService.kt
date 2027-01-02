package expo.modules.selfadb

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.drawable.Icon
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.StatFs
import android.os.SystemClock
import android.provider.Settings
import android.net.Uri
import android.util.Base64
import android.widget.Toast
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import expo.modules.selfadb.R
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import expo.modules.selfadb.quic.CastPrompt
import expo.modules.selfadb.quic.EncodeMeter
import expo.modules.selfadb.quic.FileTransportChoice
import expo.modules.selfadb.quic.LanDoubt
import expo.modules.selfadb.quic.LanWait
import expo.modules.selfadb.quic.MediaStorePendingStore
import expo.modules.selfadb.quic.PendingJournal
import expo.modules.selfadb.quic.PeerCaps
import expo.modules.selfadb.quic.QuicAction
import expo.modules.selfadb.quic.QuicCaps
import expo.modules.selfadb.quic.QuicControl
import expo.modules.selfadb.quic.QuicCore
import expo.modules.selfadb.quic.QuicFileInbound
import expo.modules.selfadb.quic.QuicFileReceiver
import expo.modules.selfadb.quic.QuicFallback
import expo.modules.selfadb.quic.QuicFileSender
import expo.modules.selfadb.quic.QuicFileStream
import expo.modules.selfadb.quic.QuicGate
import expo.modules.selfadb.quic.QuicKind
import expo.modules.selfadb.quic.QuicManager
import expo.modules.selfadb.quic.QuicParse
import expo.modules.selfadb.quic.QuicRejectReason
import expo.modules.selfadb.quic.QuicSelfTest
import expo.modules.selfadb.quic.VideoSender

/**
 * What caught a clip. The shell daemon is the only source that sees a copy on its own; every
 * other one costs the user a tap but needs no ADB, no Wi-Fi and no special permission — so a
 * dead daemon degrades capture instead of ending it.
 */
enum class ClipSource(val label: String) {
  /** The shell-UID daemon's clip-changed listener (self-ADB pipeline). */
  DAEMON("daemon"),

  /** An explicit user action: the text-selection toolbar entry, or the notification action. */
  MANUAL("manual"),
}

/**
 * Hosts the clipboard pipeline so it survives the app being swiped away.
 *
 * Now: owns the [ClipBridge] (localhost socket to the shell daemon) and posts
 * captured clips to [ClipBus] (UI when alive) + logcat.
 * Next: this is where the WS-relay client + E2E crypto will live, so clips are
 * forwarded to the Mac even when the app is fully closed.
 *
 * START_STICKY → the system restarts it (with a null intent) after a kill, and
 * it reconnects to the still-running daemon on the default port.
 */
class ClipForegroundService : Service() {

  private var bridge: ClipBridge? = null
  /** The secret [bridge] was built with, to detect a daemon relaunch under a fresh secret. */
  @Volatile private var bridgeSecret: String? = null
  /** The ONE live connection. Never assign a manager directly: go through the holder (see [ConnectionHolder] for the race it closes). */
  private val connHolder = ConnectionHolder<ConnectionManager> { it.shutdown() }
  private val conn: ConnectionManager? get() = connHolder.get()
  private var bleAdvertiser: BleAdvertiser? = null
  /** Reads + live-observes the SMS store, forwarding to the Mac over the `sms` channel. Started
   *  only when the user enabled message mirroring AND granted READ_SMS. */
  private var sms: SmsMirror? = null
  /** What the phone is playing, mirrored to the Mac (and its controls). Started only when the user
   *  turned on "Mirror media"; needs notification access, never ADB. */
  private var media: MediaMirror? = null

  /** The chunked `file` transfer currently in flight, so inbound [FileFrame.OP_ACK] frames can
   *  find its window. Single-slot on purpose: [shareExec] runs one transfer at a time. */
  @Volatile private var transfer: Transfer? = null

  /** Reassembles chunked inbound `file` transfers from the Mac (streamed to a temp file, never
   *  held whole in memory). */
  private val fileInbox by lazy {
    // Joined with the QUIC receiver (stage 2.7): a half-received file continues on the other path, in either direction.
    FileInbox(File(cacheDir, INBOX_DIR), bridge = quicFileReceiver) { ClipBus.log(it) }.also { quicFileReceiver.wsPartials = it }
  }

  /** Notification id for the next received file; incremented so arrivals stack. */
  private var fileNotifId = FILE_NOTIF_ID_BASE

  /** Serialises share-sheet sends off the main thread. One thread, so two shares can never
   *  interleave their chunks on the socket or race for the same ack window. */
  private val shareExec = Executors.newSingleThreadExecutor()

  /** Texts we recently wrote to the device clipboard, each stamped; their daemon echoes are
   *  swallowed. A time-bounded MAP (not a single slot): rapid Mac→phone clips A then B used to
   *  overwrite the slot with B before A's echo arrived, bouncing A back to the Mac as a fresh
   *  clip. Entries are consumed on match and pruned after [ECHO_WINDOW_MS]. */
  private val recentWrites = LinkedHashMap<String, Long>()

  private fun stampWrite(text: String) {
    synchronized(recentWrites) {
      pruneWritesLocked()
      recentWrites[text] = SystemClock.elapsedRealtime()
    }
  }

  /** True (and consumes the stamp) when [text] is the echo of one of our own recent writes. */
  private fun consumeEcho(text: String): Boolean {
    synchronized(recentWrites) {
      pruneWritesLocked()
      return recentWrites.remove(text) != null
    }
  }

  private fun pruneWritesLocked() {
    val cutoff = SystemClock.elapsedRealtime() - ECHO_WINDOW_MS
    recentWrites.entries.removeAll { it.value < cutoff }
  }

  /** Content hashes of images we recently wrote to the clipboard (Mac→phone), so the daemon's
   *  re-capture of that same image isn't bounced back to the Mac. Keyed by SHA-256 of the raw
   *  received bytes — the daemon reads back the exact file we wrote, so the hashes match. Mirrors
   *  [recentWrites] for text; a separate map because the key space (byte hash) is different. */
  private val recentImageWrites = LinkedHashMap<String, Long>()

  private fun stampImageWrite(hash: String) {
    synchronized(recentImageWrites) {
      val cutoff = SystemClock.elapsedRealtime() - ECHO_WINDOW_MS
      recentImageWrites.entries.removeAll { it.value < cutoff }
      recentImageWrites[hash] = SystemClock.elapsedRealtime()
    }
  }

  private fun consumeImageEcho(hash: String): Boolean {
    synchronized(recentImageWrites) {
      val cutoff = SystemClock.elapsedRealtime() - ECHO_WINDOW_MS
      recentImageWrites.entries.removeAll { it.value < cutoff }
      return recentImageWrites.remove(hash) != null
    }
  }

  private fun sha256(bytes: ByteArray): String =
    MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

  /** Last telemetry payload sent, so a battery broadcast only forwards a `stat` when it changed. */
  @Volatile private var lastStatSent: String? = null
  /** Tracks the peer-online edge so we push fresh telemetry once per (re)connect, not every tick. */
  @Volatile private var lastPeerOnline = false
  private var batteryReceiver: BroadcastReceiver? = null

  override fun onCreate() {
    super.onCreate()
    startInForeground()
    registerBatteryReceiver()
    // Our own forgotten pending rows (a QUIC file whose transfer never came back) are cleaned at every start: MediaStore's own expiry cannot be set.
    quicFileExecutor.execute { quicFileReceiver.sweep() }
  }

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    // Persist the explicit port so a null-intent START_STICKY restart (no JS) reuses it —
    // the dev variant runs on its own port, and falling back to DEFAULT_PORT would silently
    // bridge to the other install's daemon.
    val port = intent?.getIntExtra(EXTRA_PORT, DEFAULT_PORT)?.also { setClipPort(this, it) }
      ?: getClipPort(this)
    instance = this
    val daemonSecret = getDaemonSecret(this)
    if (bridge != null && bridgeSecret != daemonSecret) {
      // deploy() relaunched the daemon under a fresh secret; a bridge still holding the old
      // one would be rejected forever. Drop it and rebuild below.
      ClipBus.log("service: daemon secret changed -> restarting bridge")
      bridge?.stop()
      bridge = null
    }
    if (bridge == null) {
      ClipBus.log("service: starting bridge on :$port") // log-privacy: ok — the daemon bridge's own loopback port, not an address of anyone
      bridgeSecret = daemonSecret
      bridge = ClipBridge(
        port = port,
        secret = daemonSecret,
        onClip = { text, ts -> ingestClip(text, ts, ClipSource.DAEMON) },
        onImage = { mime, bytes, _ -> captureImage(mime, bytes) },
        onLog = { ClipBus.log(it) }
      ).also { it.start() }
    }
    // Auto-start the connection from persisted config. Also covers the null-intent START_STICKY
    // restart after the app is killed -> reconnects to the Mac with no JS runtime.
    maybeStartConnection()
    // Same for the BLE presence beacon (proximity auto-lock), if the user opted in.
    maybeStartAdvertising()
    // Re-publish the share-sheet Direct Share targets (idempotent; the system drops dynamic
    // shortcuts on some upgrade paths, and the Mac's name may have changed since last run).
    refreshShareShortcuts()
    // And the SMS mirror (live observer), if enabled + permitted. Backfill runs on the peer-online edge.
    maybeStartSmsMirroring()
    // And the media mirror, if the user turned it on. Needs no permission of its own.
    maybeStartMediaMirroring()
    // Look for a newer native release now and then, and fetch its APK in the background. Idempotent.
    AppUpdater.get(this).schedule()
    // A manual capture rides in on the same intent, handled only after the setup above: the
    // process may have been restarted by this very start, in which case `conn` was null until
    // maybeStartConnection() ran. The ConnectionManager queues until a link joins, so an
    // offline send still lands (PENDING_TTL_MS).
    if (intent?.action == ACTION_SUBMIT_CLIP) {
      intent.getStringExtra(EXTRA_TEXT)
        ?.let { ingestClip(it, System.currentTimeMillis().toDouble(), ClipSource.MANUAL) }
    }
    // A share-sheet send. Off the main thread (it reads a file and can block on acks for as
    // long as the transfer takes) but never off the service, which outlives the activity.
    if (intent?.action == ACTION_SUBMIT_SHARE) {
      val items = shareItems(intent)
      val disp = intent.getStringExtra(EXTRA_DISP) ?: FileFrame.DISP_CLIP
      if (items.isNotEmpty()) shareExec.execute { sendShared(items, disp) }
    }
    // "Send files" / "Send folder" from the Files screen: PickActivity has taken persistent read
    // grants and hands over the picked URIs (or the folder's tree URI). Walking a folder is I/O,
    // so it happens on the same single send thread as everything else.
    if (intent?.action == ACTION_SUBMIT_PICK) {
      val uris = intent.getStringArrayListExtra(EXTRA_PICK_URIS).orEmpty().map(Uri::parse)
      val tree = intent.getStringExtra(EXTRA_TREE)?.let(Uri::parse)
      shareExec.execute {
        val (items, problems) = pickedItems(uris, tree)
        if (items.isEmpty() && problems.isEmpty()) return@execute
        sendShared(items, FileFrame.DISP_SAVE, problems)
      }
    }
    // Retry a failed / cancelled picker send from the Files screen. The same file keeps the same
    // transfer id, so if the Mac still holds the partial the send resumes where it stopped.
    if (intent?.action == ACTION_RETRY_SEND) {
      val id = intent.getStringExtra(EXTRA_HISTORY_ID)
      shareExec.execute {
        val entry = id?.let { FileHistory.find(this, it) }
        val source = entry?.source
        if (entry == null || source == null) {
          toastOnMain("That send can't be retried")
        } else {
          val item = uriItem(Uri.parse(source), entry.name, entry.mime, entry.dir, entry.size, source)
          sendShared(listOf(item.withHistoryId(entry.id)), FileFrame.DISP_SAVE)
        }
      }
    }
    // The notification's Cancel button for an outgoing transfer. Handled on the main thread, so
    // it only flips a flag and wakes the sender; the send loop does the actual stopping.
    if (intent?.action == ACTION_CANCEL_TRANSFER) cancelShare()
    if (intent?.action == ACTION_CANCEL_RECEIVE) quicInbound?.cancelAll()
    if (intent?.action == ACTION_CAST_DECLINE) castPrompt.decline()
    if (intent?.action == ACTION_CANCEL_WAITING) {
      intent.getStringExtra(EXTRA_HISTORY_ID)?.let { lanWait.cancel(it)?.staged?.delete() }
    }
    // Debug builds only: the on-device QUIC check, started from `adb` (the action does nothing in a release build).
    if (intent?.action == ACTION_QUIC_SELFTEST && debuggable) runQuicSelfTest(intent.getStringExtra(EXTRA_TAMPER))
    return START_STICKY
  }

  /**
   * Single funnel for every captured clip, whatever caught it. Echo suppression, the clip
   * history and the outbound pause gate all live here so a new capture source can't
   * accidentally bypass one of them.
   */
  private fun ingestClip(text: String, ts: Double, source: ClipSource) {
    if (text.isEmpty()) return
    if (consumeEcho(text)) return // echo of our own recent write -> swallow
    ClipBus.log("clip [${source.label}]: ${text.length} chars")
    ClipBus.clip(text, ts)
    conn?.sendClip(text)
  }

  /** JS-initiated write (the clipboard-history screen's "copy again"). Deliberately skips the
   *  echo stamp [writeRemoteText] applies: this is an explicit user action, so letting a live
   *  daemon carry it back to the Mac keeps both clipboards in step. */
  fun write(text: String) = putOnClipboard(text)

  /** Whether the localhost bridge currently holds a live connection to the daemon. */
  fun isBridgeConnected(): Boolean = bridge?.isConnected() == true

  /** The daemon's own log over the bridge (no adb). Null if the bridge isn't connected. */
  fun requestDaemonLog(): String? = bridge?.requestLog()

  /** Whether the daemon keeps accepting-then-dropping the bridge (wrong secret / eviction —
   *  i.e. the daemon is owned by another install). autoStart redeploys when this is set. */
  fun isBridgeFlapping(): Boolean = bridge?.isFlapping() == true

  /**
   * Send a remote action to the Mac (e.g. "lock"). No-op if not connected.
   */
  fun sendCmd(action: String) {
    conn?.sendCmd(action)
  }

  /**
   * Forward a mirrored device notification to the Mac. Called by [NotificationListener] (same
   * process); the listener already checks [getNotificationForwarding]. No-op if not connected.
   */
  fun sendNote(json: String) {
    conn?.sendNote(json)
  }

  /**
   * Forward a batch/delta of mirrored SMS messages to the Mac. Called by [SmsMirror] (same process).
   * No-op if not connected.
   */
  fun sendSms(json: String) {
    conn?.sendSms(json)
  }

  // ---- Connection (LAN-direct preferred, relay fallback) -------------------

  /** Persist config and (re)connect — but skip the restart if nothing changed. */
  fun applyRelayConfig(
    url: String, token: String, room: String, key: String, peerName: String?,
    lanEnabled: Boolean, lanPort: Int, lanHost: String?,
  ) {
    val p = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    val unchanged = p.getString("url", null) == url &&
      p.getString("token", null) == token &&
      p.getString("room", null) == room &&
      p.getString("key", null) == key &&
      p.getString("peerName", null) == peerName &&
      p.getBoolean("lanEnabled", true) == lanEnabled &&
      p.getInt("lanPort", 0) == lanPort &&
      p.getString("lanHost", null) == lanHost
    saveConfig(this, url, token, room, key, peerName, lanEnabled, lanPort, lanHost)
    if (unchanged && conn != null) return
    reloadConnection()
    reloadAdvertiser() // room may have changed -> re-derive the beacon UUID
  }

  /** (Re)apply persisted config, replacing any running connection. */
  fun reloadConnection() {
    connHolder.replace { buildConnection() }
  }

  /** Unpair: drop the persisted config and the live connection. Stays disconnected
   *  (including across START_STICKY restarts) until a new pairing is pushed. */
  fun clearRelayConfig() {
    clearConfig(this)
    connHolder.clear()
    bleAdvertiser?.stop() // room is gone -> nothing to advertise
    bleAdvertiser = null
    ClipBus.relay("disconnected", false, null)
    updateNotification(peerOnline = false)
  }

  private fun maybeStartConnection() {
    connHolder.ensure { buildConnection() }
  }

  /** Builds and starts a manager from the persisted config, or null when nothing is configured. Called only through [connHolder]. */
  private fun buildConnection(): ConnectionManager? {
    val p = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    val room = p.getString("room", null) ?: return null
    // Fail closed: without the pairing key we can't E2E-encrypt, so don't connect. The JS
    // pairing context re-pushes setRelay(...key) on launch, which then starts us.
    val key = p.getString("key", null) ?: run { ClipBus.log("relay: waiting for pairing key"); return null }
    val url = p.getString("url", null) ?: ""
    val token = p.getString("token", null) ?: ""
    val lanEnabled = p.getBoolean("lanEnabled", true)
    val lanPort = p.getInt("lanPort", 0)
    val lanHost = p.getString("lanHost", null)
    val lanReady = lanEnabled && lanPort > 0
    if (url.isEmpty() && !lanReady) {
      ClipBus.log("connection: nothing configured (no relay, LAN off)")
      return null
    }
    ClipBus.log("connection starting (relay=${if (url.isEmpty()) "none" else "on"}, lan=${if (lanReady) lanPort else "off"})")
    return ConnectionManager(
      context = this,
      relayUrl = url,
      token = token,
      room = room,
      key = key,
      lanEnabled = lanEnabled,
      lanPort = lanPort,
      lanHost = lanHost,
      onClipReceived = { text ->
        writeRemoteText(text)
        ClipBus.macClip(text, System.currentTimeMillis().toDouble())
      },
      onStatReceived = { json ->
        ClipBus.macStat(json)
        rememberMacName(json)
        rememberMacCaps(json)
        rememberLanHints(json)
        handleMediaCommand(json)
        resumeWaiting() // the Mac's `caps` arrive in a stat, a moment after the LAN link itself
      },
      onFileReceived = { bytes -> applyFile(bytes) },
      onSmsReceived = { json -> handleInboundSms(json) },
      onCmdReceived = { action -> handleInboundCmd(action) },
      onStatus = { transport, status, peerOnline, error, attempt ->
        ClipBus.relay(status, peerOnline, error, transport, attempt)
        updateNotification(peerOnline)
        // Give the Mac fresh battery + name + SMS history the moment it (re)connects, without
        // waiting for a change. The Mac store is in-memory, so a (re)connect re-backfills (the Mac
        // upserts by id, so it's idempotent).
        if (peerOnline && !lastPeerOnline) {
          pushBatteryStat(force = true)
          sms?.backfill()
          pushMediaSnapshot()
        }
        if (!peerOnline) macCaps.peerWentOffline()
        lastPeerOnline = peerOnline
        resumeWaiting()
      },
      // A QUIC session needs the LAN-direct link: when it goes away the session ends (stage 1.8).
      onLanLost = { quicManager?.linkLost() },
      // The last Mac address that joined: tried the moment Wi-Fi is up, before mDNS has answered (a campus Wi-Fi dropped its multicast).
      rememberedLan = p.getString(PREF_LAST_LAN, null),
      onLanRemember = { lanHost, lanPort -> rememberLan(lanHost, lanPort) },
      discoveryEnabled = !(debuggable && p.getBoolean(PREF_DEBUG_NO_MDNS, false)),
      log = { ClipBus.log(it) },
    ).also { it.start() }
  }

  // ---- File transfer (Mac -> phone clipboard image) -------------------------
  // Plaintext layout (byte-exact contract with the Mac's `FileFrame.payload`):
  //   u16 BE header-len ‖ header JSON utf8 ‖ raw image bytes.   Header v1: {"mime":"image/…"}.

  /**
   * Put text on the system clipboard, daemon-first with a direct fallback.
   *
   * The daemon write stays preferred while the bridge is up: it's the proven path, and the
   * daemon is the one that re-reads the resulting change. When the daemon is gone we write
   * through [ClipboardManager] ourselves — background clipboard *writes* are allowed (only
   * reads are focus-gated), the same reasoning [applyFile] already relies on for images.
   * Without the fallback a dead daemon made every inbound clip a silent no-op while the log
   * still claimed success, so ADB dying took this direction down with it even though it never
   * needed ADB.
   *
   * The two paths log distinctly on purpose: killing the daemon and watching for
   * "clip -> clipboard direct" is how we confirm background *text* writes behave like the
   * image write does. Once confirmed on-device the daemon branch can be dropped entirely.
   */
  private fun putOnClipboard(text: String) {
    val b = bridge
    if (b != null && b.isConnected()) {
      b.write(text)
      ClipBus.log("clip -> clipboard via daemon (${text.length})")
      return
    }
    try {
      val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
      clipboard.setPrimaryClip(ClipData.newPlainText("Text", text))
      ClipBus.log("clip -> clipboard direct (${text.length})")
    } catch (e: Exception) {
      ClipBus.log("clip -> clipboard failed (${e.message})")
    }
  }

  /** A clip the Mac sent us. [stampWrite] first: a live daemon's clip-changed listener will
   *  re-read this text and try to forward it straight back, and [consumeEcho] drops that. */
  private fun writeRemoteText(text: String) {
    stampWrite(text)
    putOnClipboard(text)
  }

  /** Handle an inbound `file` frame from the Mac. Five shapes arrive on this one entry point:
   *  a whole clipboard image (the original shape), one chunk of a larger file, a one-frame file,
   *  and an [FileFrame.OP_ACK] / [FileFrame.OP_NACK] for a transfer *we* are sending.
   *
   *  Every frame carrying an `id` is answered — that is the Mac sender's flow control, and
   *  without it a big file would outrun the relay's 8 MiB per-peer buffer and get the phone
   *  disconnected mid-transfer. A chunk is acked once it is stored, and **the last one only once
   *  the file is actually saved**: a file we couldn't write is *nacked*, so the Mac reports the
   *  failure instead of a delivery that never happened. Clipboard images carry no `id` and aren't
   *  answered. */
  private fun applyFile(bytes: ByteArray) {
    var frame: FileFrame? = null
    try {
      frame = FileFrame.parse(bytes)
      if (frame == null) { ClipBus.log("file: frame malformed"); return }

      if (frame.op == FileFrame.OP_ACK) {
        // Flow control for our own outbound transfer — see [sendAsFile].
        val t = transfer
        if (t != null && t.id == frame.id) {
          // Before the release: the sender reads `have` the moment it wakes.
          frame.have?.let { if (it > t.have) t.have = it }
          t.window.release()
        }
        return
      }
      if (frame.op == FileFrame.OP_NACK) {
        // The Mac refused or couldn't store a chunk of what we're sending: record why, and
        // release enough permits to wake [sendAsFile] wherever it is blocked (window or drain).
        val t = transfer
        if (t != null && t.id == frame.id) {
          t.failed = frame.reason ?: "Your Mac couldn't save it"
          t.window.release(ACK_WINDOW + 1)
        }
        return
      }

      if (!frame.isSingle) {
        when (val result = fileInbox.accept(frame)) {
          is FileInbox.Result.Buffered -> {
            postTransferProgress(
              notifId = TRANSFER_IN_NOTIF_ID,
              title = "Receiving from your Mac",
              name = frame.name ?: "File",
              done = result.received,
              total = result.total,
            )
            ackFrame(frame, have = result.have)
          }
          is FileInbox.Result.Rejected -> {
            clearTransferProgress(TRANSFER_IN_NOTIF_ID)
            nackFrame(frame, "Your phone couldn't accept it")
          }
          is FileInbox.Result.DoneInPlace -> {
            // The last chunk landed in a QUIC partial's own pending row, which is published: nothing to copy, nothing to delete.
            clearTransferProgress(TRANSFER_IN_NOTIF_ID)
            recordSavedFile(FileSink.sanitize(result.name, result.mime), Uri.parse(result.uri), result.mime, result.dir, result.size)
            ackFrame(frame)
          }
          is FileInbox.Result.Done -> {
            clearTransferProgress(TRANSFER_IN_NOTIF_ID)
            val done = result.completed
            var saved = false
            try {
              if (done.disp == FileFrame.DISP_SAVE) {
                saved = saveIncomingFile(done.file, done.name, done.mime, done.dir)
              } else {
                // Clipboard images are always fit into one frame by the sender, so a chunked one
                // is a peer bug; reading it whole to paste it would be an unbounded allocation.
                ClipBus.log("file: chunked clipboard images aren't supported (${done.file.length()} B)")
              }
            } finally {
              done.file.delete()
            }
            if (saved) ackFrame(frame) else nackFrame(frame, "Your phone couldn't save it")
          }
        }
        return
      }

      if (frame.disp == FileFrame.DISP_SAVE) {
        val staged = File(File(cacheDir, INBOX_DIR).apply { mkdirs() }, "in-${System.currentTimeMillis()}")
        var saved = false
        try {
          staged.writeBytes(frame.bytes)
          saved = saveIncomingFile(staged, frame.name, frame.mime, frame.dir)
        } finally {
          staged.delete()
        }
        if (saved) ackFrame(frame) else nackFrame(frame, "Your phone couldn't save it")
      } else {
        applyClipboardImage(frame.bytes, frame.mime)
      }
    } catch (e: Exception) {
      ClipBus.log("file apply failed: ${e.message}")
      frame?.let { nackFrame(it, "Your phone hit an error saving it") }
    }
  }

  /** Acknowledge one stored chunk. No-op for a frame without an `id` (a clipboard image). */
  private fun ackFrame(frame: FileFrame, have: Int? = null) {
    frame.id?.let { conn?.sendFile(FileFrame.ack(it, frame.seq, have)) }
  }

  /** Tell the Mac this chunk — and so the file — was not stored, so it stops now. */
  private fun nackFrame(frame: FileFrame, reason: String) {
    frame.id?.let { conn?.sendFile(FileFrame.nack(it, frame.seq, reason)) }
  }

  /** Put a received image on the system clipboard as a FileProvider content URI.
   *
   *  Goes through [ClipboardManager] directly (background clipboard *writes* are allowed; only
   *  reads are focus-gated) — NOT through the shell daemon, which is text-only and holds no
   *  grant to our provider. The daemon's clip-changed listener reads no text off a URI clip,
   *  so nothing echoes back to the Mac ([recentWrites] stays untouched). */
  private fun applyClipboardImage(bytes: ByteArray, mime: String) {
    val ext = if (mime == "image/jpeg") "jpg" else "png"
    val dir = File(cacheDir, "clips").apply { mkdirs() }
    // Reap stale clips by AGE, not wholesale: a paste target may still be streaming a
    // previous image off its FileProvider URI (slow editor), and deleting it mid-decode
    // breaks that read. 30 s comfortably outlives any real paste.
    val reapCutoff = System.currentTimeMillis() - CLIP_FILE_REAP_MS
    dir.listFiles()?.filter { it.lastModified() < reapCutoff }?.forEach { it.delete() }
    // Fresh timestamped name so a paste target never serves a cached read of an old URI.
    val file = File(dir, "clip-${System.currentTimeMillis()}.$ext")
    file.outputStream().use { it.write(bytes) }

    // Stamp the raw image bytes' hash BEFORE putting them on the clipboard: the daemon's
    // clip-changed listener will re-read this exact file and try to forward it back to the Mac;
    // [captureImage] consumes this stamp and drops that echo.
    stampImageWrite(sha256(bytes))

    val uri = FileProvider.getUriForFile(this, "$packageName.selfadb.fileprovider", file)
    val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    clipboard.setPrimaryClip(ClipData.newUri(contentResolver, "Image", uri))
    ClipBus.macClip("[Image]", System.currentTimeMillis().toDouble())
    ClipBus.log("file -> clipboard image ($mime, ${file.length()} B)")
  }

  /** Write a completed `disp:"save"` transfer into shared Downloads (under [dir] when the Mac
   *  sent a folder) and raise a notification — nothing about this lands on the clipboard, so the
   *  notification is the only thing that makes the file discoverable. Tapping it opens the file.
   *  Returns whether the file was really written: the Mac's receipt depends on it. */
  private fun saveIncomingFile(source: File, name: String?, mime: String, dir: String?): Boolean {
    val display = FileSink.sanitize(name, mime)
    val uri = FileSink.saveToDownloads(this, source, name, mime, dir)
    if (uri == null) {
      ClipBus.log("file: save to Downloads failed")
      postFileNotification("Couldn't save file", display, null, mime)
      FileHistory.record(this, HistoryEntry(
        direction = "in", name = display, dir = FileSink.sanitizeDir(dir).ifEmpty { null }, size = source.length(),
        mime = mime, ts = System.currentTimeMillis(), status = "failed", error = "Couldn't save it",
      ))
      return false
    }
    recordSavedFile(display, uri, mime, dir, source.length())
    return true
  }

  /** A received file is in Downloads (by the WebSocket path or by QUIC): put it in the history and announce it. */
  private fun recordSavedFile(display: String, uri: Uri, mime: String, dir: String?, size: Long) {
    FileHistory.record(this, HistoryEntry(
      direction = "in", name = display, dir = FileSink.sanitizeDir(dir).ifEmpty { null }, size = size,
      mime = mime, ts = System.currentTimeMillis(), status = "done", progress = 100, uri = uri.toString(),
    ))
    ClipBus.log("file saved to Downloads ($size B)")
    postReceivedNotification(display, uri, mime, FileSink.sanitizeDir(dir).substringBefore('/').ifEmpty { null })
  }

  private var receivedCount = 0
  private var receivedTop: String? = null
  private var receivedLastAt = 0L

  /** One notification for everything that arrives in a burst, updated in place. A folder can be
   *  hundreds of files and a multi-file send several; a banner each would bury the shade. The
   *  first file of a burst is announced by name and opens on tap; later ones turn it into a count
   *  (`4 files in Photos` when they share a folder, else `3 files`). A gap of
   *  [RECEIVED_NOTIF_QUIET_MS] starts a fresh burst, so a file sent later announces itself again. */
  private fun postReceivedNotification(display: String, uri: Uri, mime: String, top: String?) {
    val now = SystemClock.elapsedRealtime()
    if (now - receivedLastAt > RECEIVED_NOTIF_QUIET_MS) receivedCount = 0
    receivedLastAt = now
    receivedCount++
    if (receivedCount == 1) {
      receivedTop = top
      receivedPosts.submit { postFileNotification("Saved from your Mac", display, uri, mime, RECEIVED_NOTIF_ID) }
      return
    }
    if (receivedTop != top) receivedTop = null // the burst spans folders (or mixes folder and loose files)
    val body = receivedTop?.let { "$receivedCount files in $it" } ?: "$receivedCount files"
    receivedPosts.submit { postFileNotification("Saved from your Mac", body, null, "*/*", RECEIVED_NOTIF_ID) }
  }

  /** Android silently drops an app's notification updates beyond about five a second: a folder of 50 small files ended at "16 files". */
  private val receivedPosts = LatestOnly(
    now = SystemClock::elapsedRealtime,
    schedule = { delayMs, run -> Handler(Looper.getMainLooper()).postDelayed(run, delayMs) },
  )

  /** Last post time per progress notification, so a fast transfer doesn't hammer the notification
   *  manager — it rate-limits updates, and at 640 KiB a chunk a LAN transfer can fire dozens a
   *  second. Keyed by notification id; there is one per direction. */
  private val lastProgressPost = java.util.concurrent.ConcurrentHashMap<Int, Long>()

  /**
   * Show (or update) the progress bar for a transfer in flight. Throttled to
   * [PROGRESS_THROTTLE_MS], except for the final step of what we SEND, which always posts so the bar visibly
   * reaches the end instead of stopping at whatever the last throttled update showed. (A received file's bar goes
   * away at that point, and a folder of small ones would post a final step for each: see [receivedPosts].)
   *
   * Its own low-importance channel: this is a running status, not an event, and it must never
   * make a sound or a heads-up on every file.
   */
  private fun postTransferProgress(
    notifId: Int, title: String, name: String, done: Int, total: Int, cancelAction: String? = null,
  ) {
    val now = SystemClock.elapsedRealtime()
    val complete = done >= total && notifId == TRANSFER_OUT_NOTIF_ID
    if (!complete && now - (lastProgressPost[notifId] ?: 0L) < PROGRESS_THROTTLE_MS) return
    lastProgressPost[notifId] = now

    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      nm.createNotificationChannel(
        NotificationChannel(CHANNEL_TRANSFER, "File transfers", NotificationManager.IMPORTANCE_LOW)
      )
    }
    val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      Notification.Builder(this, CHANNEL_TRANSFER)
    } else {
      @Suppress("DEPRECATION") Notification.Builder(this)
    }
    val percent = if (total > 0) done * 100 / total else 0
    cancelAction?.let { builder.addAction(cancelTransferAction(it)) }
    nm.notify(
      notifId,
      builder
        .setContentTitle(title)
        .setContentText(name)
        .setSubText("$percent%")
        .setSmallIcon(R.drawable.ic_stat_link)
        .setProgress(total, done, false)
        .setOnlyAlertOnce(true)
        // NOT ongoing: a transfer that dies in a way we can't observe (process death mid-send)
        // would otherwise leave an undismissable notification behind.
        .setOngoing(false)
        .build()
    )
  }

  /** "Cancel" on a progress notification ([action] says which direction). A `getService` PendingIntent to our own
   *  already-running foreground service: the Android 12+ notification-trampoline ban is about
   *  activities started from a service, not this. */
  private fun cancelTransferAction(action: String): Notification.Action =
    Notification.Action.Builder(
      Icon.createWithResource(this, R.drawable.ic_stat_link),
      "Cancel",
      PendingIntent.getService(
        this,
        REQ_CANCEL_TRANSFER,
        Intent(this, ClipForegroundService::class.java).setAction(action),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
      ),
    ).build()

  /** Take the progress bar down — on completion, on failure, and on a rejected chunk. */
  private fun clearTransferProgress(notifId: Int) {
    (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(notifId)
  }

  /** Heads-up for a file that arrived from the Mac. [uri] non-null makes the notification open it. */
  private fun postFileNotification(title: String, body: String, uri: Uri?, mime: String, notifId: Int = -1) {
    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      nm.createNotificationChannel(
        NotificationChannel(CHANNEL_FILE, "Received files", NotificationManager.IMPORTANCE_DEFAULT)
      )
    }
    val contentIntent = uri?.let {
      val view = Intent(Intent.ACTION_VIEW)
        .setDataAndType(it, mime)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
      PendingIntent.getActivity(
        this, fileNotifId, view, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
      )
    }
    val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      Notification.Builder(this, CHANNEL_FILE)
    } else {
      @Suppress("DEPRECATION") Notification.Builder(this)
    }
    val notification = builder
      .setContentTitle(title)
      .setContentText(body)
      .setSmallIcon(R.drawable.ic_stat_link)
      .setAutoCancel(true)
      .apply { contentIntent?.let { setContentIntent(it) } }
      .build()
    // A fresh id per file so several arrivals stack instead of overwriting each other.
    nm.notify(if (notifId >= 0) notifId else fileNotifId++, notification)
  }

  /** A clipboard image the daemon captured on the phone → forward to the Mac. Drops the echo of
   *  our own Mac→phone write, and fits the image under the relay
   *  frame cap (the same ~700 KB budget the Mac uses) before sealing it into a `file` frame. */
  private fun captureImage(mime: String, bytes: ByteArray) {
    try {
      if (consumeImageEcho(sha256(bytes))) return // echo of our own recent write -> swallow
      // Visible skip reasons so the Logs screen shows exactly why an image wasn't forwarded.
      val fit = fitImage(bytes, mime)
      if (fit == null) { ClipBus.log("image capture skipped (can't fit under the frame budget)"); return }
      ClipBus.log("image -> Mac (${fit.second}, ${fit.first.size} B)")
      conn?.sendFile(FileFrame.encode(fit.second, fit.first))
    } catch (e: Exception) {
      ClipBus.log("image capture failed: ${e.message}")
    }
  }

  // ---- Share-sheet sends (ShareActivity -> here) ----------------------------
  // The activity has already copied the shared bytes into cacheDir/outbox (its URI grant dies
  // with it), so this side only has a path. Runs on [shareExec] — a single thread, so two
  // transfers can never interleave on one ack window or one socket.

  /** Set by the notification's Cancel button; read by the send loop between chunks. Reset at the
   *  start of each batch, so a Cancel can only ever stop the batch the user was looking at. */
  @Volatile private var shareCancelled = false

  /** Files too big for the relay that wait for the LAN (stage 2.8). */
  private val lanWait: LanWait<SendItem> by lazy {
    LanWait(
      rows = { FileHistory.list(this) },
      record = { FileHistory.record(this, it) },
      rebuild = { row -> row.source?.let { uriItem(Uri.parse(it), row.name, row.mime, row.dir, row.size, it).withHistoryId(row.id) } },
    )
  }

  /** Which path a file of [size] bytes takes right now (stage 2.1's rule, plus the "it spoke QUIC a moment ago" of stage 2.8). */
  private fun transportFor(size: Long): FileTransportChoice = FileTransportChoice.choose(
    if (ClipBus.onLan()) FileTransportChoice.Link.LAN else FileTransportChoice.Link.RELAY, macCaps.caps, size, isClipboardImage = false,
  ).orWait(macCaps.lastSpokeQuic)

  /** Sends what waits for the LAN once QUIC is possible again: the same rows, the same transfer ids, so each continues where it stopped. Cheap to
   *  call on every link change and stat; it runs on [shareExec], so a running batch finishes first and one file is never taken twice. */
  private fun resumeWaiting() {
    if (!quicAvailable()) return
    try {
      shareExec.execute {
        if (conn == null) return@execute
        val items = lanWait.take(ready = quicAvailable()).map { it.second }
        if (items.isEmpty()) return@execute
        ClipBus.log("files: the LAN is back, continuing ${items.size} waiting file(s)")
        sendShared(items, FileFrame.DISP_SAVE, resumed = true)
      }
    } catch (e: java.util.concurrent.RejectedExecutionException) {
      // The service is going down; the rows keep waiting for the next start.
    }
  }

  /** Stop the outgoing batch: nothing more is read or sent, and a sender blocked on the ack window
   *  (or the final drain) is woken at once — the same over-release trick a nack uses. There is no
   *  `cancel` frame: an old peer would parse an unknown `op` as a data chunk, so the Mac simply
   *  drops the partial file with its idle sweep. */
  private fun cancelShare() {
    shareCancelled = true
    transfer?.let {
      it.failed = CANCELLED
      it.window.release(ACK_WINDOW + 1)
    }
  }

  /** Turn a share intent into [SendItem]s. Each entry is either a copy [ShareActivity] already
   *  staged in our cache (small files: the proven path) or, when none was made, the content URI
   *  itself — read straight through a grant that rides in on this intent (`ClipData` +
   *  `FLAG_GRANT_READ_URI_PERMISSION`), so a large file is streamed instead of copied first. */
  private fun shareItems(intent: Intent): List<SendItem> {
    val paths = intent.getStringArrayListExtra(EXTRA_PATHS).orEmpty()
    val uris = intent.getStringArrayListExtra(EXTRA_URIS).orEmpty()
    val names = intent.getStringArrayListExtra(EXTRA_NAMES).orEmpty()
    val mimes = intent.getStringArrayListExtra(EXTRA_MIMES).orEmpty()
    val sizes = intent.getLongArrayExtra(EXTRA_SIZES)
    return paths.indices.mapNotNull { i ->
      val name = names.getOrNull(i) ?: "shared"
      val mime = mimes.getOrNull(i) ?: "application/octet-stream"
      val path = paths[i]
      if (path.isNotEmpty()) {
        val file = File(path)
        SendItem(
          name, mime, null, file.length(), file.lastModified() / 1000, { file.inputStream() }, staged = file,
          openFd = { android.os.ParcelFileDescriptor.open(file, android.os.ParcelFileDescriptor.MODE_READ_ONLY) },
        )
      } else {
        val uri = uris.getOrNull(i)?.let(Uri::parse) ?: return@mapNotNull null
        uriItem(uri, name, mime, null, sizes?.getOrNull(i) ?: -1L)
      }
    }
  }

  /** A [SendItem] streamed straight from a content [uri] (no cache copy). [size] < 0 asks the provider. */
  private fun uriItem(uri: Uri, name: String, mime: String, dir: String?, size: Long, source: String? = null): SendItem {
    val (queriedSize, modified) = queryUriMeta(uri)
    return SendItem(
      name = name, mime = mime, dir = dir,
      size = if (size >= 0) size else queriedSize,
      mtime = modified,
      open = {
        contentResolver.openInputStream(uri) ?: throw java.io.IOException("no stream for $uri")
      },
      source = source,
      openFd = { contentResolver.openFileDescriptor(uri, "r") ?: throw java.io.IOException("no descriptor for $uri") },
    )
  }

  /** (size, last-modified seconds) for a content URI, best effort: providers differ on the column
   *  names (documents: `last_modified` in ms; MediaStore: `date_modified` in s). -1 / 0 when unknown. */
  private fun queryUriMeta(uri: Uri): Pair<Long, Long> {
    var size = -1L
    var modified = 0L
    try {
      contentResolver.query(uri, null, null, null, null)?.use { c ->
        if (c.moveToFirst()) {
          c.getColumnIndex(android.provider.OpenableColumns.SIZE).takeIf { it >= 0 && !c.isNull(it) }?.let { size = c.getLong(it) }
          c.getColumnIndex("last_modified").takeIf { it >= 0 && !c.isNull(it) }?.let { modified = c.getLong(it) / 1000 }
          if (modified == 0L) {
            c.getColumnIndex("date_modified").takeIf { it >= 0 && !c.isNull(it) }?.let { modified = c.getLong(it) }
          }
        }
      }
    } catch (e: Exception) {
      ClipBus.log("share: metadata query failed (${e.javaClass.simpleName})")
    }
    return size to modified
  }

  private fun SendItem.withHistoryId(id: String) = SendItem(name, mime, dir, size, mtime, open, staged, source, id, openFd)

  /** Turn picker results into [SendItem]s: each file streams straight from its URI, a folder is
   *  walked (keeping its structure as `dir`). Returns the items plus anything left out and why.
   *  Every item keeps its URI as `source`, which is what makes Retry possible later (the picker
   *  took a persistent read grant). */
  private fun pickedItems(uris: List<Uri>, tree: Uri?): Pair<List<SendItem>, List<String>> {
    val items = ArrayList<SendItem>()
    val problems = ArrayList<String>()
    for (uri in uris) {
      val (name, size) = queryNameAndSize(uri)
      val mime = contentResolver.getType(uri) ?: "application/octet-stream"
      items += uriItem(uri, name ?: uri.lastPathSegment ?: "file", mime, null, size, source = uri.toString())
    }
    if (tree != null) {
      try {
        val docs = ContentResolverTree(contentResolver, tree)
        val walk = FolderWalker.walk(docs, docs.rootId(), docs.rootName())
        problems += walk.problems
        for (w in walk.files) {
          val docUri = docs.documentUri(w.doc.id)
          items += SendItem(
            name = w.doc.name, mime = w.doc.mime.ifEmpty { "application/octet-stream" }, dir = w.dir,
            size = w.doc.size, mtime = w.doc.modified,
            open = { contentResolver.openInputStream(docUri) ?: throw java.io.IOException("no stream for $docUri") },
            source = docUri.toString(),
            openFd = { contentResolver.openFileDescriptor(docUri, "r") ?: throw java.io.IOException("no descriptor for $docUri") },
          )
        }
      } catch (e: Exception) {
        ClipBus.log("folder walk failed (${e.javaClass.simpleName})")
        problems += "Couldn't read that folder"
      }
    }
    return items to problems
  }

  private fun queryNameAndSize(uri: Uri): Pair<String?, Long> {
    var name: String? = null
    var size = -1L
    try {
      contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME, android.provider.OpenableColumns.SIZE), null, null, null)
        ?.use { c ->
          if (c.moveToFirst()) {
            if (!c.isNull(0)) name = c.getString(0)
            if (!c.isNull(1)) size = c.getLong(1)
          }
        }
    } catch (e: Exception) {
      ClipBus.log("pick: metadata query failed (${e.javaClass.simpleName})")
    }
    return name to size
  }

  /** Send what the user picked from the share sheet, then delete every staged copy. Toasts the
   *  outcome once, however many files there were: this is a fire-and-forget action with no app UI
   *  to update, and one toast per file would flash past unread. */
  private fun sendShared(items: List<SendItem>, disp: String, problems: List<String> = emptyList(), resumed: Boolean = false) {
    shareCancelled = false
    try {
      val link = conn
      when {
        // A resumed file has its row already: if the link went away again just now, [sendAsFile] parks it again.
        link == null || (!resumed && !ClipBus.peerOnline()) -> toastOnMain(NOT_CONNECTED)
        disp == FileFrame.DISP_SAVE -> toastOnMain(sendAllAsFiles(link, items, problems))
        else -> {
          // The clipboard holds one image, so there is nothing to batch: the clipboard entry
          // only ever receives a single stream.
          val f = items.first()
          val file = f.staged
          toastOnMain(
            when {
              file == null -> "That image is too large to paste"
              !file.isFile -> "Couldn't read ${f.name}"
              else -> sendToClipboard(link, file, f.mime)
            }
          )
        }
      }
    } catch (e: Exception) {
      ClipBus.log("share send failed (${e.javaClass.simpleName})")
      toastOnMain("Couldn't send that")
    } finally {
      // A waiting file still needs its staged copy.
      items.mapNotNull { it.staged }.forEach { copy -> if (!lanWait.anyHeld { it.staged == copy }) copy.delete() }
    }
    resumeWaiting() // the LAN may have come back between a file's break and its pause
  }

  /** Send files one after another under ONE progress notification — the bar is the whole batch's
   *  chunk progress, the text names the file in flight with its own percentage
   *  (`rapor.pdf (50%)`), and the title carries the position (`Sending 2/5 to your Mac`). Returns
   *  the single toast to show at the end. */
  private fun sendAllAsFiles(link: ConnectionManager, files: List<SendItem>, problems: List<String> = emptyList()): String {
    val chunkCounts = files.map { it.chunkCount }
    val totalChunks = chunkCounts.sum()
    var chunksBefore = 0
    var sent = 0
    var waiting = 0
    var cancelled = false
    val failures = ArrayList<String>()

    // One Files-screen row per file, up front, so the screen shows the whole batch (queued) and a
    // retry reuses its row instead of adding another.
    val rows = files.map { f ->
      FileHistory.record(
        this,
        HistoryEntry(
          id = f.historyId ?: java.util.UUID.randomUUID().toString(), direction = "out", name = f.name,
          dir = f.dir, size = f.size, mime = f.mime, ts = System.currentTimeMillis(), status = "queued", source = f.source,
        ),
      )
    }.toMutableList()
    fun mark(i: Int, status: String, error: String? = null, progress: Int? = null, persist: Boolean = true) {
      rows[i] = FileHistory.record(this, rows[i].copy(status = status, error = error, progress = progress ?: rows[i].progress), persist)
    }

    val gate = ProgressGate(now = SystemClock::elapsedRealtime)
    var stoppedAt = files.size
    try {
      for ((i, f) in files.withIndex()) {
        if (shareCancelled) { cancelled = true; stoppedAt = i; break }
        val title = if (files.size > 1) "Sending ${i + 1}/${files.size} to your Mac" else "Sending to your Mac"
        val before = chunksBefore
        mark(i, "active", progress = 0)
        val failure = sendAsFile(link, f) { chunk, count ->
          val pct = chunk * 100 / count
          postTransferProgress(
            TRANSFER_OUT_NOTIF_ID, title, "${f.name} ($pct%)", before + chunk, totalChunks, cancelAction = ACTION_CANCEL_TRANSFER,
          )
          // Progress for the Files screen, throttled; in memory only (a status change persists).
          if (gate.pass()) mark(i, "active", progress = pct, persist = false)
        }
        chunksBefore += chunkCounts[i]
        if (failure == null) {
          sent++
          mark(i, "done", progress = 100)
        } else if (failure == WAITING) {
          // Not an error and not in the way: the next files go on, this one continues when the LAN is back.
          waiting++
          lanWait.park(rows[i], f.withHistoryId(rows[i].id))
          ClipBus.log("files: a file is waiting for the LAN")
        } else if (failure == CANCELLED) {
          cancelled = true
          mark(i, "cancelled")
          stoppedAt = i + 1
          break
        } else {
          failures += failure
          mark(i, "failed", error = failure)
          stoppedAt = i + 1
          // The Mac or the link is gone: the rest would each wait out the same timeout.
          if (failure == MAC_STOPPED) break
          stoppedAt = files.size
        }
      }
    } finally {
      clearTransferProgress(TRANSFER_OUT_NOTIF_ID)
      // Whatever never got its turn: cancelled if the user stopped it, failed if the link died.
      for (i in stoppedAt until files.size) {
        if (rows[i].status == "queued") mark(i, if (cancelled) "cancelled" else "failed", error = if (cancelled) null else "Not sent")
      }
    }

    val note = if (problems.isEmpty()) "" else " · ${problems.first()}" + if (problems.size > 1) " (+${problems.size - 1} more)" else ""
    return when {
      cancelled -> "Cancelled — $sent of ${files.size} sent"
      waiting == files.size -> if (waiting == 1) "${files[0].name} is waiting for your Mac's Wi-Fi" else "$waiting files are waiting for your Mac's Wi-Fi"
      waiting > 0 -> "$sent of ${files.size} saved on your Mac · $waiting waiting for Wi-Fi$note"
      files.size == 1 -> if (sent == 1) "Saved ${files[0].name} on your Mac$note" else failures.first()
      failures.isEmpty() -> "Saved $sent files on your Mac$note"
      sent == 0 -> failures.first()
      else -> "$sent of ${files.size} saved on your Mac$note"
    }
  }

  /** Share → the Mac's clipboard: one frame, downscaled to fit, exactly like a copied image.
   *  Losing resolution is correct here — the user asked to paste it, not to keep it. */
  private fun sendToClipboard(link: ConnectionManager, file: File, mime: String): String {
    // [fitImage] works on a whole ByteArray, so an enormous source would OOM before it ever
    // got to sample it down. Files past this are a "Send as a File" job anyway.
    if (file.length() > MAX_CLIPBOARD_SOURCE_BYTES) return "That image is too large to paste"
    val fit = fitImage(file.readBytes(), mime) ?: return "Couldn't fit that image"
    link.sendFile(FileFrame.encode(fit.second, fit.first))
    ClipBus.log("share -> Mac clipboard (${fit.second}, ${fit.first.size} B)")
    return "Sent to your Mac's clipboard"
  }

  /** Share → a file saved on the Mac, at original quality, in [FileFrame.CHUNK_RAW_BYTES] chunks.
   *
   *  Two independent relay limits shape this, and tripping either one drops the connection
   *  rather than just the frame:
   *
   *   - **Buffer.** The relay hangs up on a peer buffering more than 8 MiB (`maxPayloadBytes * 8`),
   *     so blasting every chunk at once would disconnect the Mac partway through. At most
   *     [ACK_WINDOW] chunks stay unacked ([FileFrame.OP_ACK]), holding the relay near 3 MB.
   *   - **Rate.** `RATE_LIMIT_MSGS` frames per `RATE_LIMIT_WINDOW_MS` (120 / 10 s), counted per
   *     connection — and a big file is a lot of frames. [RELAY_CHUNK_INTERVAL_MS] keeps us well
   *     under it. LAN-direct talks straight to the Mac with no such limit, so it isn't paced.
   *
   *  The final drain means the success toast is a real delivery receipt, not an optimistic
   *  guess — the only send path here that can say that. */
  private fun sendAsFile(
    link: ConnectionManager, item: SendItem,
    onChunk: (sent: Int, count: Int) -> Unit,
  ): String? {
    val name = item.name
    val total = item.size
    if (total <= 0L) return "$name is empty"
    // Which path this file takes (stage 2.1's rule, acted on since stage 2.5). A fixed sentence in the log: nothing about the file or the peer.
    val verdict = transportFor(total)
    ClipBus.log("files: transport choice ${verdict.logWord}")
    when (verdict) {
      FileTransportChoice.QUIC -> {
        // No size limit here. When no session can be had the file still goes the old way if that way can carry it.
        // A file only QUIC can carry settles and tries once more even when there was no session at all (stage 2.8): right after the LAN comes
        // back the link state can be stale for a moment, and there is no other path to try.
        val tooBigForWs = total > FileFrame.MAX_TRANSFER_BYTES
        var reached = 0 // chunks, over both attempts
        val counted = { chunk: Int, of: Int -> reached = maxOf(reached, chunk); onChunk(chunk, of) }
        val sent = sendOverQuic(item, counted)
        when {
          sent is QuicSend.Done -> return sent.failure
          sent == QuicSend.LinkLost || tooBigForWs -> {
            // Stage 2.7: the stream broke part way. The Mac keeps what it got; which path is right NOW decides what happens.
            when (QuicFallback.settle({ transportFor(total) }, { shareCancelled })) {
              QuicFallback.Settled.WS -> ClipBus.log("files: the link moved to the relay, continuing over the WebSocket path")
              QuicFallback.Settled.QUIC -> when (val again = sendOverQuic(item, counted)) {
                is QuicSend.Done -> return again.failure
                QuicSend.Unavailable, QuicSend.LinkLost ->
                  return when {
                    transportFor(total) == FileTransportChoice.WAIT_FOR_LAN -> WAITING
                    tooBigForWs && waitsAfterDoubt(link, item, reached.toLong() * FileFrame.CHUNK_RAW_BYTES) -> WAITING
                    shareCancelled -> CANCELLED
                    sent == QuicSend.Unavailable -> "$name needs your Mac on the same Wi-Fi"
                    else -> MAC_STOPPED
                  }
              }
              QuicFallback.Settled.WAIT_FOR_LAN -> return WAITING
              QuicFallback.Settled.TOO_LARGE -> return "$name is too large"
              QuicFallback.Settled.CANCELLED -> return CANCELLED
            }
          }
        }
      }
      FileTransportChoice.WAIT_FOR_LAN -> return WAITING
      FileTransportChoice.TOO_LARGE -> return "$name is too large"
      FileTransportChoice.WS -> if (total > FileFrame.MAX_TRANSFER_BYTES) return "$name is too large"
    }
    val count = item.chunkCount
    val id = item.transferId
    val t = Transfer(id)
    transfer = t
    ClipBus.log("share -> Mac file ($total B, $count chunk(s), id=$id)")
    try {
      val buf = ByteArray(FileFrame.CHUNK_RAW_BYTES)
      var lastSentAt = 0L
      item.open().use { input ->
        var seq = 0
        while (seq < count) {
          // Resume: the Mac's acks say how many leading chunks it already holds from an earlier
          // attempt at this same file (same id). Skip them — clamped so the last chunk is always
          // sent, because that is what completes the file and earns the final ack. Chunks already
          // in the window when the first ack lands are simply re-sent (at most [ACK_WINDOW]).
          val have = minOf(t.have, count - 1)
          if (seq < have) {
            input.skipFully((have - seq).toLong() * FileFrame.CHUNK_RAW_BYTES)
            ClipBus.log("share: resuming $id from chunk $have of $count")
            seq = have
            onChunk(seq, count)
            continue
          }
          if (!t.window.tryAcquire(ACK_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
            ClipBus.log("share: timed out waiting for ack ${seq - ACK_WINDOW} of $id")
            return MAC_STOPPED
          }
          // A nack or a cancel wakes this with permits to spare; `failed` says which.
          t.failed?.let { return if (it == CANCELLED) CANCELLED else "$name: $it" }
          if (shareCancelled) return CANCELLED
          val read = fill(input, buf)
          if (read <= 0) return "Couldn't read $name"
          // Re-read the transport each chunk: a LAN link can drop to the relay mid-transfer.
          val pace = if (ClipBus.onLan()) 0L else RELAY_CHUNK_INTERVAL_MS
          val wait = pace - (SystemClock.elapsedRealtime() - lastSentAt)
          if (wait > 0) Thread.sleep(wait)
          link.sendFile(
            FileFrame.encode(item.mime, buf, 0, read, name, item.dir, FileFrame.DISP_SAVE, id, seq, count)
          )
          lastSentAt = SystemClock.elapsedRealtime()
          seq++
          // Progress is counted in chunks *sent*, not acked: the ack window means the two differ
          // by at most [ACK_WINDOW], which is invisible on a transfer of any real size — and the
          // final drain below is what makes the completion honest.
          onChunk(seq, count)
        }
      }
      // Reclaim the whole window: every outstanding chunk has been acked once we can.
      repeat(ACK_WINDOW) {
        if (!t.window.tryAcquire(ACK_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
          ClipBus.log("share: transfer $id never fully acked")
          return MAC_STOPPED
        }
        t.failed?.let { return if (it == CANCELLED) CANCELLED else "$name: $it" }
      }
      ClipBus.log("share: file $id delivered")
      return null
    } catch (e: java.io.IOException) {
      // The source vanished or its grant is gone (a content URI whose permission didn't outlive
      // the activity, a file deleted mid-send).
      ClipBus.log("share: read failed (${e.javaClass.simpleName})")
      return "Couldn't read $name"
    } catch (e: SecurityException) {
      ClipBus.log("share: access denied (${e.javaClass.simpleName})")
      return "Couldn't read $name"
    } finally {
      transfer = null
    }
  }

  /** The file over a QUIC stream (stage 2.5): the same contract as the WebSocket loop (`null` = delivered, else a sentence; [CANCELLED] and
   *  [MAC_STOPPED] mean what they mean there), or [QuicSend.Unavailable] when no session could be had and nothing was sent. */
  private fun sendOverQuic(item: SendItem, onChunk: (sent: Int, count: Int) -> Unit): QuicSend {
    val openFd = item.openFd ?: return QuicSend.Unavailable // an item that cannot give a descriptor stays on the WebSocket path
    quic()
    val sender = quicSender ?: return QuicSend.Unavailable
    val count = item.chunkCount
    val header = QuicFileStream.Header(item.dir, item.transferId, item.mime, item.mtime, item.name, item.size)
    ClipBus.log("share -> Mac file over QUIC (${item.size} B)")
    val outcome = sender.send(
      header,
      openFd = { openFd().detachFd() },
      isCancelled = { shareCancelled },
      onProgress = { done -> onChunk(QuicFileSender.chunksFor(done, count, FileFrame.CHUNK_RAW_BYTES), count) },
    )
    return when (outcome) {
      is QuicFileSender.Outcome.Delivered -> { onChunk(count, count); QuicSend.Done(null) }
      QuicFileSender.Outcome.Cancelled -> QuicSend.Done(CANCELLED)
      QuicFileSender.Outcome.Broke -> QuicSend.LinkLost
      QuicFileSender.Outcome.Unreadable -> QuicSend.Done("Couldn't read ${item.name}")
      QuicFileSender.Outcome.NoSession -> QuicSend.Unavailable
      is QuicFileSender.Outcome.Refused -> QuicSend.Done(
        when (outcome.code) {
          // Somebody at the Mac stopped it: the same end as our own Cancel, for the whole batch (stage 2.9).
          QuicFileStream.WireError.CANCELLED -> CANCELLED
          QuicFileStream.WireError.SPACE -> "${item.name}: your Mac is out of space"
          QuicFileStream.WireError.BUSY, QuicFileStream.WireError.TOO_MANY -> "${item.name}: your Mac is busy receiving files"
          else -> "${item.name}: your Mac couldn't save it"
        },
      )
    }
  }

  /** Two QUIC attempts failed although the link still reads LAN: reconnects it and says whether the file waits ([LanDoubt]). */
  private fun waitsAfterDoubt(link: ConnectionManager, item: SendItem, reached: Long): Boolean {
    val before = link.lanJoins
    link.recheckLan()
    val answered = LanDoubt.awaitAnswer(before, joins = { link.lanJoins }, isCancelled = { shareCancelled })
    if (shareCancelled) return false
    ClipBus.log(if (answered) "files: the Mac answers but QUIC does not get through" else "files: the Mac does not answer, waiting for it")
    return lanDoubt.mayWait(item.transferId, reached, answered)
  }

  /** How a QUIC attempt ended for [sendAsFile]: a verdict ([failure] null = delivered) or "no session, nothing was sent". */
  private sealed class QuicSend {
    class Done(val failure: String?) : QuicSend()
    object Unavailable : QuicSend()

    /** The stream broke part way (stage 2.7): the caller asks which path the file takes now. */
    object LinkLost : QuicSend()
  }

  /** Read until [buf] is full or the stream ends — `InputStream.read` is allowed to return
   *  short, and `readNBytes` is API 33 (this module ships to 30). */
  private fun fill(input: InputStream, buf: ByteArray): Int {
    var n = 0
    while (n < buf.size) {
      val r = input.read(buf, n, buf.size - n)
      if (r < 0) break
      n += r
    }
    return n
  }

  /** One chunked `file` transfer in flight. [window] starts full; a send takes a permit and an
   *  ack returns one, so at most [ACK_WINDOW] chunks are ever unacknowledged. */
  private class Transfer(val id: String) {
    val window = Semaphore(ACK_WINDOW)

    /** Set by an inbound [FileFrame.OP_NACK]: the Mac could not store the file, and why. */
    @Volatile var failed: String? = null

    /** Leading chunks the Mac says it already holds (an ack's `have`); only ever grows. */
    @Volatile var have = 0
  }

  private fun toastOnMain(msg: String) {
    Handler(Looper.getMainLooper()).post {
      Toast.makeText(applicationContext, msg, Toast.LENGTH_SHORT).show()
    }
  }

  /** Fit a raw image under [RAW_IMAGE_BUDGET]: a small PNG passes through; anything bigger is
   *  downscaled + JPEG-compressed down a (scale, quality) ladder until it fits. Returns
   *  (bytes, mime) or null when even the smallest step won't fit (or the image won't decode). */
  private fun fitImage(bytes: ByteArray, mime: String): Pair<ByteArray, String>? {
    // Already under budget and a format the receiver handles (png/jpeg) → send as-is, no re-encode.
    if (bytes.size <= RAW_IMAGE_BUDGET && (mime == "image/png" || mime == "image/jpeg")) return bytes to mime
    val bmp = decodeBounded(bytes) ?: return null
    for ((scale, quality) in IMAGE_FIT_STEPS) {
      val scaled = if (scale < 1f) {
        Bitmap.createScaledBitmap(
          bmp,
          (bmp.width * scale).toInt().coerceAtLeast(1),
          (bmp.height * scale).toInt().coerceAtLeast(1),
          true,
        )
      } else {
        bmp
      }
      val out = ByteArrayOutputStream()
      scaled.compress(Bitmap.CompressFormat.JPEG, (quality * 100).toInt(), out)
      if (out.size() <= RAW_IMAGE_BUDGET) return out.toByteArray() to "image/jpeg"
    }
    return null
  }

  /** Decode capped at [MAX_DECODE_PIXELS] via `inSampleSize`. A full-resolution decode is fine
   *  for the screenshots the clipboard path sees, but the share sheet hands us camera photos —
   *  a 50 MP frame is ~200 MB as ARGB_8888 and takes the foreground service down with it. */
  private fun decodeBounded(bytes: ByteArray): Bitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sample = 1
    while (bounds.outWidth.toLong() * bounds.outHeight / (sample.toLong() * sample) > MAX_DECODE_PIXELS) {
      sample *= 2
    }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply {
      inSampleSize = sample
    })
  }

  // ---- Direct Share (the share sheet's top row) ----------------------------

  /**
   * Publish the two share targets as long-lived dynamic shortcuts. `res/xml/selfadb_shortcuts.xml`
   * only *authorises* a target; the shortcut pushed here is what actually draws the entry in the
   * share sheet's top row, alongside Quick Share's nearby devices and WhatsApp's contacts.
   *
   * Excluded from the launcher surface: these exist to be shared *to*, and adding two entries to
   * the app's long-press menu that do nothing but open the app would be noise.
   *
   * Idempotent — re-pushing the same id updates it — so it runs on every start and again whenever
   * the Mac's name arrives or changes.
   */
  private fun refreshShareShortcuts() {
    try {
      val mac = getMacName(this)
      val shortcuts = listOf(
        shareShortcut(
          id = SHORTCUT_CLIPBOARD,
          short = "Clipboard",
          long = if (mac != null) "Clipboard on $mac" else "Send to your Mac's clipboard",
          icon = R.drawable.ic_share_clipboard,
          category = CATEGORY_CLIPBOARD,
          target = ShareToClipboardActivity::class.java,
        ),
        shareShortcut(
          id = SHORTCUT_FILE,
          short = "Save file",
          long = if (mac != null) "Save on $mac" else "Save a file on your Mac",
          icon = R.drawable.ic_share_file,
          category = CATEGORY_FILE,
          target = ShareAsFileActivity::class.java,
        ),
      )
      // The result matters: this returns false (no throw) when the push is rejected — the
      // per-app quota is full, or the system is rate-limiting a background caller.
      val ok = ShortcutManagerCompat.addDynamicShortcuts(this, shortcuts)
      ClipBus.log(
        "share shortcuts: published=$ok, max=${ShortcutManagerCompat.getMaxShortcutCountPerActivity(this)}" +
          ", rateLimited=${ShortcutManagerCompat.isRateLimitingActive(this)}"
      )
    } catch (e: Exception) {
      // Never fatal: OEM launchers have their own shortcut quotas and some reject the push.
      ClipBus.log("share shortcuts not published: ${e.message}")
    }
  }

  private fun shareShortcut(
    id: String,
    short: String,
    long: String,
    icon: Int,
    category: String,
    target: Class<*>,
  ): ShortcutInfoCompat =
    ShortcutInfoCompat.Builder(this, id)
      .setShortLabel(short)
      .setLongLabel(long)
      .setLongLived(true)
      .setIcon(IconCompat.createWithResource(this, icon))
      .setCategories(setOf(category))
      // Required by the builder even though Direct Share replaces it with the real share intent.
      .setIntent(Intent(this, target).setAction(Intent.ACTION_DEFAULT))
      .setExcludedFromSurfaces(ShortcutInfoCompat.SURFACE_LAUNCHER)
      .build()

  /** Note the Mac's name off its `stat` frame, so the Direct Share entries can say whose Mac this
   *  is instead of a generic "your Mac". Persisted (the shortcuts outlive the process) and only
   *  re-pushed when it actually changed — a `stat` arrives on every battery tick. */
  /** What the Mac told us it can do (`stat.caps`, stage 1.4). Empty until a stat with `caps` arrives, so an old Mac is "not supported". */
  private val macCaps = PeerCaps()

  /** The one gate for anything that needs QUIC: connected over the LAN-direct link AND the Mac speaks `q1`. (The UI uses it from stage 1.8.) */
  fun quicAvailable(): Boolean = macCaps.quicAvailable(ClipBus.onLan())

  /** The `caps` of a Mac `stat`. A stat without a usable `caps` leaves what is known alone. */
  private fun rememberMacCaps(json: String) {
    val stat = try { JSONObject(json) } catch (e: Exception) { return }
    macCaps.applyStat(stat)
  }

  /** The Mac's own LAN addresses (`stat.lan`): handed to the connection, which tries them when it is on Wi-Fi without a LAN link. */
  private fun rememberLanHints(json: String) {
    val stat = try { JSONObject(json) } catch (e: Exception) { return }
    val update = StatLan.parse(stat)
    if (update is StatLan.Update.Hints) conn?.offerLanHints(update.hints)
  }

  /** Persists the address of a LAN link that authenticated (memory of the last good Mac address; never logged). */
  private fun rememberLan(lanHost: String, lanPort: Int) {
    val p = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    val now = "$lanHost:$lanPort"
    if (p.getString(PREF_LAST_LAN, null) != now) p.edit().putString(PREF_LAST_LAN, now).apply()
  }

  /** Debug builds only (via the debug receiver): switch mDNS off/on and reconnect, to prove the other ways of finding the Mac. */
  fun debugSetDiscovery(on: Boolean) {
    if (!debuggable) return
    getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(PREF_DEBUG_NO_MDNS, !on).apply()
    ClipBus.log("lan-debug: mDNS discovery ${if (on) "on" else "off"}")
    reloadConnection()
  }

  /** Debug builds only: one log line saying which link is active (so a script need not infer it from older log lines). */
  fun debugLogLink() {
    if (!debuggable) return
    ClipBus.log("lan-debug: link is ${if (ClipBus.onLan()) "lan" else "not lan"}")
  }

  /**
   * Debug builds only: send a file that a script staged in `cacheDir/outbox` (`adb shell run-as <pkg> cp …`) to the Mac, exactly as the share
   * sheet's "Send as a File" would. Lets `scripts/files-ui-check.sh` keep a transfer in progress long enough to look at the Files screen.
   */
  fun debugSendFile(fileName: String) {
    if (!debuggable) return
    val file = File(File(cacheDir, "outbox"), File(fileName).name) // same folder ShareActivity stages into
    if (!file.isFile) { ClipBus.log("files-debug: nothing staged to send"); return }
    ClipBus.log("files-debug: sending a staged file (${file.length() / 1_000_000} MB)")
    submitShare(this, listOf(ShareRef(file.absolutePath, Uri.fromFile(file), file.name, "application/octet-stream", file.length())), FileFrame.DISP_SAVE)
  }

  /**
   * Debug builds only (stage 2.9): send every file staged in `cacheDir/outbox/<dirName>` as ONE batch that keeps the folder, as "Send folder" does.
   */
  fun debugSendFolder(dirName: String) {
    if (!debuggable) return
    val root = File(File(cacheDir, "outbox"), File(dirName).name)
    val items = root.listFiles().orEmpty().filter { it.isFile }.sortedBy { it.name }.map { f ->
      SendItem(
        name = f.name, mime = "application/octet-stream", dir = root.name, size = f.length(), mtime = f.lastModified() / 1000,
        open = { f.inputStream() }, staged = f,
        openFd = { android.os.ParcelFileDescriptor.open(f, android.os.ParcelFileDescriptor.MODE_READ_ONLY) },
      )
    }
    if (items.isEmpty()) { ClipBus.log("files-debug: nothing staged to send"); return }
    ClipBus.log("files-debug: sending a staged folder (${items.size} files)")
    shareExec.execute { sendShared(items, FileFrame.DISP_SAVE) }
  }

  /** Debug builds only (stage 2.9): the receiving bar's Cancel button, and a line with the number of half-received files. */
  fun debugCancelReceive() { if (debuggable) quicInbound?.cancelAll() }
  fun debugLogPartials() { if (debuggable) ClipBus.log("files-debug: partials=${quicFileReceiver.partials().size}") }

  /**
   * Debug builds only (stage 2.3): asks the Mac's Debug build to push a test file (`size` bytes of a fixed pattern) over the QUIC session that
   * `runQuicSelfTest("file")` holds open. The file arrives through the real receiver; the Mac's verdict is logged as `quic-file-pull: PUSHED …`.
   */
  fun debugPullFile(size: Long, id: String) {
    if (!debuggable) return
    val sent = quicManager?.sendSessionLine("PUSH $size $id pull-$id.bin") == true
    ClipBus.log(if (sent) "quic-file-pull: requested ${size / 1_000_000} MB" else "quic-file-pull: FAIL no session (start one with the file self-test)")
  }

  /**
   * Debug builds only (stage 2.4): pushes a test file (`size` bytes of the fixed pattern) TO THE MAC over the QUIC session that `runQuicSelfTest("file")`
   * holds open. The Mac's receiver writes it; the verdict is logged as `quic-file-push: SENT …` (fixed words and numbers).
   */
  fun debugPushFile(size: Long, id: String) {
    if (!debuggable) return
    val sent = quicManager?.debugSendTestFile(size, id) == true
    ClipBus.log(if (sent) "quic-file-push: sending ${size / 1_000_000} MB" else "quic-file-push: FAIL no session (start one with the file self-test)")
  }

  /** Debug builds only: forget the remembered Mac address and reconnect. */
  fun debugForgetLan() {
    if (!debuggable) return
    getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove(PREF_LAST_LAN).apply()
    ClipBus.log("lan-debug: remembered address forgotten")
    reloadConnection()
  }

  private fun rememberMacName(json: String) {
    val name = try {
      JSONObject(json).optString("name").takeIf { it.isNotBlank() }
    } catch (e: Exception) {
      null
    } ?: return
    if (name == getMacName(this)) return
    getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit().putString(KEY_MAC_NAME, name).apply()
    refreshShareShortcuts()
  }

  // ---- Telemetry (battery + name -> Mac) -----------------------------------
  // Lives in the service so it keeps reporting even when the JS app is swiped away. Sends a `stat`
  // frame (E2E-encrypted by the active link) carrying {"level":N,"charging":bool,"name":"…"}.

  /** Send the current battery to the Mac if it changed since the last send (or `force` on connect). */
  private fun pushBatteryStat(force: Boolean = false) {
    val payload = batteryStatPayload() ?: return
    if (!force && payload == lastStatSent) return
    lastStatSent = payload
    conn?.sendStat(payload)
  }

  /** This phone's telemetry as the wire payload, or null if the battery can't be read. */
  private fun batteryStatPayload(): String? {
    val intent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED)) ?: return null
    val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
    val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
    if (level < 0 || scale <= 0) return null
    val pct = (level * 100 / scale).coerceIn(0, 100)
    val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
    val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
      status == BatteryManager.BATTERY_STATUS_FULL
    val stat = JSONObject()
      .put("level", pct)
      .put("charging", charging)
      .put("name", deviceName())
    // Stage 1.4/1.7: tell the Mac this phone speaks `q1` — true when the Rust client is in this build (an x86 emulator, or a build made
    // without `build-so.sh`, has no libquic_core.so and must not claim it).
    val caps = QuicCaps.advertised(QuicCore.isAvailable())
    if (caps.isNotEmpty()) stat.put("caps", org.json.JSONArray(caps))
    return stat.toString()
  }

  /** User-set device name (Settings.Global "device_name") when available, else the hardware model. */
  private fun deviceName(): String {
    val name = try {
      Settings.Global.getString(contentResolver, "device_name")
    } catch (e: Exception) {
      null
    }
    return if (!name.isNullOrBlank()) name else Build.MODEL
  }

  private fun registerBatteryReceiver() {
    if (batteryReceiver != null) return
    val r = object : BroadcastReceiver() {
      override fun onReceive(context: Context?, intent: Intent?) = pushBatteryStat()
    }
    batteryReceiver = r
    // ACTION_BATTERY_CHANGED is a protected system broadcast (exempt from Android 14's
    // mandatory-flag rule), but declare NOT_EXPORTED anyway - nothing else should ever
    // deliver into this receiver.
    ContextCompat.registerReceiver(
      this, r, IntentFilter(Intent.ACTION_BATTERY_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED
    )
  }

  private fun unregisterBatteryReceiver() {
    val r = batteryReceiver ?: return
    batteryReceiver = null
    try { unregisterReceiver(r) } catch (e: Exception) {}
  }

  // ---- BLE presence beacon (proximity auto-lock) ---------------------------

  /**
   * Live toggle of the presence beacon. When on, advertise the pairing-derived UUID so the Mac
   * can lock when this phone leaves; when off, stop advertising. Persisted so a START_STICKY
   * restart with no JS keeps honoring it.
   */
  fun setProximityAdvertise(enabled: Boolean) {
    setProximityAdvertiseEnabled(this, enabled)
    if (enabled) {
      maybeStartAdvertising()
    } else {
      bleAdvertiser?.stop()
      bleAdvertiser = null
    }
  }

  private fun maybeStartAdvertising() {
    if (!getProximityAdvertise(this)) return
    val room = getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString("room", null) ?: return
    if (bleAdvertiser == null) bleAdvertiser = BleAdvertiser(applicationContext) { ClipBus.log(it) }
    bleAdvertiser?.start(room)
  }

  /** Restart advertising under a (possibly) new room — e.g. after a re-pair. */
  private fun reloadAdvertiser() {
    bleAdvertiser?.stop()
    bleAdvertiser = null
    maybeStartAdvertising()
  }

  // ---- SMS mirroring (SmsMirror -> Mac) ------------------------------------
  // Lives in the service so reads + the live observer survive an app swipe. Gated by the forwarding
  // toggle AND the READ_SMS runtime grant.

  private fun hasSmsPermission(): Boolean =
    checkSelfPermission(Manifest.permission.READ_SMS) == PackageManager.PERMISSION_GRANTED

  /** Start the live SMS observer if enabled + permitted (idempotent). The peer-online edge does
   *  the actual backfill; this just keeps the delta-observer running. */
  private fun maybeStartSmsMirroring() {
    if (sms != null) return
    if (!getSmsForwarding(this) || !hasSmsPermission()) return
    sms = SmsMirror(
      this,
      send = { json -> sendSms(json) },
      log = { ClipBus.log(it) },
      onSendPermissionDenied = { postSmsSendPermissionAlert() },
    ).also { it.start() }
  }

  /** A reply requested from the Mac, routed here from the relay/LAN inbound `sms` dispatch. */
  fun receiveSmsReply(addr: String, body: String, corr: String) {
    sms?.sendReply(addr, body, corr)
  }

  /** Parse a decrypted inbound `sms` payload from the Mac. The only inbound shape the phone
   *  receives is `{"op":"send","corr","addr","body"}` (batch/add are Mac-only). */
  private fun handleInboundSms(json: String) {
    val o = try { JSONObject(json) } catch (e: Exception) { return }
    if (o.optString("op") != "send") return
    val corr = o.optString("corr")
    val addr = o.optString("addr")
    val body = o.optString("body")
    if (corr.isEmpty() || addr.isEmpty() || body.isEmpty()) return
    receiveSmsReply(addr, body, corr)
  }

  /**
   * A decrypted `cmd` from the Mac (QUIC plan stage 1.2), from whichever link is active. A JSON object goes to the QUIC control
   * dispatcher (stage 1.3 wires it in; until then it is only logged); a plain string is an unknown action and is ignored. It never
   * answers and never acts on an unknown action. Only lengths are logged: an action can carry a session id, a port or a token.
   */
  private fun handleInboundCmd(action: String) {
    InboundCmd.route(
      action,
      onJson = { dispatchCmdJson(it) },
      onIgnored = { kind, length ->
        val what = if (kind == InboundCmd.Kind.EMPTY) "empty" else "unknown"
        ClipBus.log("cmd: ignored $what action ($length chars)")
      },
    )
  }

  private val debuggable: Boolean
    get() = applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0

  /** The phone's QUIC session host (stage 1.7), made on the first `q.*` action or debug request; nothing runs before that. */
  @Volatile
  private var quicManager: QuicManager? = null

  /** One thread for everything the QUIC file receiver does: a MediaStore call can take tens of milliseconds and must not stall the Rust client's thread. */
  private val quicFileExecutor by lazy { Executors.newSingleThreadExecutor { Thread(it, "quic-files").apply { isDaemon = true } } }

  /** The rules for a file the Mac pushes over QUIC (stage 2.3): the pending MediaStore row, the register in `noBackupFilesDir`, free space. */
  private val quicFileReceiver by lazy {
    QuicFileReceiver(
      store = MediaStorePendingStore(this),
      journal = PendingJournal(File(File(noBackupFilesDir, INBOX_DIR), "journal.json")),
      freeBytes = { StatFs(Environment.getExternalStorageDirectory().path).availableBytes },
      now = System::currentTimeMillis,
      relativePath = FileSink::relativePath,
      sanitizeName = FileSink::sanitize,
      log = { ClipBus.log(it) },
    ).also { it.onPartialsChanged = { ClipBus.onPartialFiles?.invoke() } }
  }

  private val quicFileListener = object : QuicFileInbound.Listener {
    override fun onProgress(header: QuicFileStream.Header, done: Long) {
      // In thousandths: byte counts of a big file do not fit the bar's Int.
      postTransferProgress(
        TRANSFER_IN_NOTIF_ID, "Receiving from your Mac", FileSink.sanitize(header.name, header.mime),
        (done * 1000 / header.size.coerceAtLeast(1)).toInt(), 1000, cancelAction = ACTION_CANCEL_RECEIVE,
      )
    }

    override fun onSaved(uri: String, header: QuicFileStream.Header) {
      clearTransferProgress(TRANSFER_IN_NOTIF_ID)
      recordSavedFile(FileSink.sanitize(header.name, header.mime), Uri.parse(uri), header.mime, header.dir, header.size)
    }

    override fun onFailed(header: QuicFileStream.Header, code: QuicFileStream.WireError?) {
      clearTransferProgress(TRANSFER_IN_NOTIF_ID)
      // Stopped by the person holding the phone: they know. The partial shows up under "Incomplete" on the Files screen.
      if (code == QuicFileStream.WireError.CANCELLED) {
        ClipBus.log("quic file: the transfer was cancelled here")
        return
      }
      // `null` = the link broke: the partial is kept and the same file resumes when it is sent again, so there is nothing to report yet.
      if (code == null) {
        ClipBus.log("quic file: the transfer was interrupted")
        return
      }
      val display = FileSink.sanitize(header.name, header.mime)
      val reason = when (code) {
        QuicFileStream.WireError.SPACE -> "Not enough space on your phone"
        QuicFileStream.WireError.SIZE -> "The file arrived incomplete"
        else -> "Couldn't save it"
      }
      ClipBus.log("quic file: the transfer failed (${code.wire})")
      postFileNotification("Couldn't save file", display, null, header.mime)
      FileHistory.record(this@ClipForegroundService, HistoryEntry(
        direction = "in", name = display, dir = FileSink.sanitizeDir(header.dir).ifEmpty { null }, size = header.size,
        mime = header.mime, ts = System.currentTimeMillis(), status = "failed", error = reason,
      ))
    }
  }

  private var quicSender: QuicFileSender? = null

  /** Touched on [shareExec] only. */
  private val lanDoubt = LanDoubt()

  @Volatile private var quicInbound: QuicFileInbound? = null

  private fun quicFileSender(manager: QuicManager): QuicFileSender =
    QuicFileSender(manager, closeFd = { android.os.ParcelFileDescriptor.adoptFd(it).close() }, log = { ClipBus.log(it) }).also { quicSender = it }

  /** The Mac's request to see this screen: the question to the user, and the capture that follows a yes (stage 3.2). */
  val castPrompt: CastPrompt by lazy {
    CastPrompt(
      this, answer = { yes, tooLate -> quicManager?.userAnswered(yes, tooLate) ?: tooLate() }, endSession = { quicManager?.end() },
      tell = { quicManager?.sendSessionLine(it.line()) }, picture = picture,
    )
  }

  /** The encoded screen goes to the Mac (stage 3.4); debug builds measure the encoder beside it. */
  private val picture by lazy { VideoSender({ data, ptsUs, config -> quicManager?.sendFrame(data, ptsUs, config) ?: false }, also = if (debuggable) encodeMeter else null) }

  internal val encodeMeter by lazy { EncodeMeter({ ClipBus.log(it) }) }

  internal fun debugQuic(): QuicManager? = if (debuggable) quic() else null

  private fun quic(): QuicManager = quicManager ?: synchronized(this) {
    quicManager ?: QuicManager.create(
      sendAction = { sendCmd(QuicControl.encode(it)) },
      lanHost = { conn?.activeLanHost() },
      onLan = { ClipBus.onLan() },
      // Files are served in every build (stage 2.5); the debug `echo` only in debug builds; screen and camera add their kinds later.
      supportedKinds = if (debuggable) setOf(QuicKind.FILE, QuicKind.ECHO) else setOf(QuicKind.FILE),
      // A request from the Mac is accepted without asking for a file (the user already chose to send it); the debug `echo` too in debug builds.
      autoAcceptKinds = if (debuggable) setOf(QuicKind.FILE, QuicKind.ECHO) else setOf(QuicKind.FILE),
      // The screen needs the user's yes. Debug builds only until phase 3 is complete: a release build answers `unsupported`.
      consentKinds = if (debuggable) setOf(QuicKind.CAST) else emptySet(),
      log = { ClipBus.log(it) },
    ).also { manager ->
      // The Mac's debug "QUIC test session": once we accepted it, run the echo check on it ourselves.
      manager.onMacRequestAccepted = { kind -> if (debuggable && kind == QuicKind.ECHO) QuicSelfTest(manager, ClipBus::log).attach() }
      manager.onAskUser = { castPrompt.ask() }
      manager.onStopAsking = { castPrompt.stopAsking() }
      manager.onCastConnected = { wish -> castPrompt.sessionOpened(wish) }
      manager.onCastEnded = { castPrompt.sessionEnded() }
      manager.onKeyFrameWanted = { castPrompt.requestKeyFrame() }
      manager.onEncodeAs = { castPrompt.wishIs(it) }
      // The files the Mac pushes over QUIC: the receiver decides, the manager answers the core.
      manager.files = QuicFileInbound(quicFileReceiver, manager, quicFileExecutor, quicFileListener) { ClipBus.log(it) }.also { quicInbound = it }
      // The files this side sends over QUIC (stage 2.5): the sender waits for the core's verdicts, which the manager forwards.
      manager.outbound = quicFileSender(manager)
      quicManager = manager
    }
  }

  /** Debug builds only: the end-to-end check of stage 1.7 (see `mobile/scripts/quic-device-test.sh`). */
  fun runQuicSelfTest(mode: String?) {
    if (!debuggable) return
    if (mode == "end") { // a held session (`hold`, `file`) is over: the device scenarios call this when they are done
      quicManager?.end()
      ClipBus.log("quic-selftest: ended by request")
      return
    }
    val kind = when (mode) {
      "fp" -> QuicSelfTest.Mode.Fp
      "tok" -> QuicSelfTest.Mode.Tok
      "hold" -> QuicSelfTest.Mode.Hold
      "force" -> QuicSelfTest.Mode.Force
      "file" -> QuicSelfTest.Mode.File
      else -> QuicSelfTest.Mode.None
    }
    when {
      !QuicCore.isAvailable() -> ClipBus.log("quic-selftest: FAIL library unavailable")
      // The gate: the controls (and the test) are only for a Mac that announced `q1` on the LAN-direct link. `force` skips it on purpose.
      kind != QuicSelfTest.Mode.Force && !quicAvailable() -> ClipBus.log("quic-selftest: FAIL the Mac does not offer QUIC here (no q1 or not on the LAN)")
      else -> QuicSelfTest(quic(), ClipBus::log).start(kind)
    }
  }

  /**
   * For the developer screen (stage 1.8): is QUIC usable right now and if not why, the session's state and the last outcome in plain words.
   * Never carries an address, port, fingerprint, token or session id.
   */
  fun quicStatus(): Map<String, Any?> {
    val library = QuicCore.isAvailable()
    val gate = QuicGate.outgoing(active = false, onLan = ClipBus.onLan(), caps = macCaps.caps, kindSupported = debuggable)
    val reason = when {
      !library -> "this build has no QUIC library"
      gate == QuicGate.Outgoing.Hidden -> "the Mac does not offer QUIC (an older app, or it has not said so yet)"
      gate == QuicGate.Outgoing.Refused(QuicRejectReason.RELAY) -> "needs the same Wi-Fi (the LAN-direct link)"
      gate is QuicGate.Outgoing.Refused -> "this build does not serve a test session"
      else -> null
    }
    return mapOf(
      "available" to (library && gate == QuicGate.Outgoing.Proceed),
      "state" to (quicManager?.state?.toString() ?: "Idle"),
      "last" to quicManager?.lastOutcome,
      "reason" to reason,
      "debuggable" to debuggable,
      // The link's numbers while a session is open (else null): for the diagnostics report. Counts and milliseconds only.
      "rttMs" to quicManager?.stats?.rttMs,
      "lostPackets" to quicManager?.stats?.lostPackets,
      "congestionEvents" to quicManager?.stats?.congestionEvents,
    )
  }

  /** Debug builds only: one log line with the status (fixed words and numbers), so a script can read it with `adb logcat`. */
  fun logQuicStatus() {
    if (!debuggable) return
    val s = quicStatus()
    ClipBus.log("quic-selftest: STATUS available=${s["available"]} state=${s["state"]} rtt=${s["rttMs"]} lost=${s["lostPackets"]} congestion=${s["congestionEvents"]}")
  }

  /**
   * A JSON `cmd` action from the Mac: parse it as one of the `q.*` actions. The `echo` kind exists in a debuggable build only. Only fixed
   * texts and lengths are logged, never the action: a session id, a port, a fingerprint and a token ride in it.
   */
  private fun dispatchCmdJson(json: String) {
    when (val parsed = QuicControl.parse(json, allowEcho = debuggable)) {
      is QuicParse.Action -> {
        val what = when (parsed.action) {
          is QuicAction.Request -> "request"
          is QuicAction.Accept -> "accept"
          is QuicAction.Offer -> "offer"
          is QuicAction.Reject -> "reject"
          is QuicAction.End -> "end"
        }
        ClipBus.log("cmd: quic $what received")
        quic().handle(parsed.action)
      }
      QuicParse.Unknown -> ClipBus.log("cmd: json ignored, unknown action (${json.length} chars)")
      is QuicParse.Invalid -> ClipBus.log("cmd: json invalid (${parsed.code})")
    }
  }

  /** Public hook for the module after the user grants SMS access from Settings — starts the
   *  observer and pushes an immediate backfill so the Mac fills without waiting for a reconnect. */
  fun startSmsMirroring() {
    maybeStartSmsMirroring()
    sms?.backfill()
  }

  /** Live toggle of message mirroring. Persisted so a START_STICKY restart with no JS honors it. */
  fun applySmsForwarding(enabled: Boolean) {
    setSmsForwarding(this, enabled)
    if (enabled) {
      startSmsMirroring()
    } else {
      sms?.stop()
      sms = null
    }
  }

  // ---- Media mirroring (MediaMirror <-> Mac) -----------------------------------
  // Rides the `stat` frame (no new frame type, so the relay needs no change). Gated by the
  // "Mirror media" switch (default OFF: what you listen to is personal). NOT gated by ADB — the
  // only grant it wants is the notification access the app already asks for.

  private fun maybeStartMediaMirroring() {
    if (media != null || !getMediaForwarding(this)) return
    media = MediaMirror(
      this,
      send = { json -> conn?.sendStat(json) },
      log = { ClipBus.log(it) },
    ).also { it.start() }
  }

  /** The Mac (re)connected: give it the card. When mirroring is off, say so — otherwise the Mac
   *  can't tell "off" from "nothing playing" and would show the wrong empty state. */
  private fun pushMediaSnapshot() {
    val m = media
    if (m != null) m.pushSnapshot() else conn?.sendStat(MediaState.statUnavailable("off"))
  }

  /** A `mediaCmd` in a `stat` from the Mac. A stat without one is the common case. */
  private fun handleMediaCommand(json: String) {
    if (media == null || !json.contains("mediaCmd")) return
    MediaState.parseCommand(json)?.let { media?.control(it) }
  }

  /** The notification listener (re)bound: a mirror that had no access can look again. */
  fun refreshMedia() {
    media?.refresh()
  }

  /** Live toggle of media mirroring. Persisted so a START_STICKY restart with no JS honors it. */
  fun applyMediaForwarding(enabled: Boolean) {
    setMediaForwarding(this, enabled)
    if (enabled) {
      maybeStartMediaMirroring()
      media?.pushSnapshot()
    } else {
      media?.stop(reason = "off")
      media = null
    }
  }

  override fun onDestroy() {
    AppUpdater.get(this).cancelSchedule()
    shareExec.shutdownNow()
    unregisterBatteryReceiver()
    quicManager?.shutdown()
    quicManager = null
    connHolder.clear()
    bleAdvertiser?.stop()
    bleAdvertiser = null
    sms?.stop()
    sms = null
    media?.stop(reason = null) // the link is going down too; nothing to tell the Mac
    media = null
    bridge?.stop()
    bridge = null
    instance = null
    super.onDestroy()
  }

  override fun onBind(intent: Intent?): IBinder? = null

  private fun startInForeground() {
    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      nm.createNotificationChannel(
        NotificationChannel(CHANNEL, "Link to macOS", NotificationManager.IMPORTANCE_LOW)
      )
      // NONE importance keeps the status-bar icon hidden while the foreground service runs;
      // the notification still lives in the shade. IMPORTANCE_MIN used to be enough but leaks
      // the icon on Android 12+ and OEM skins (e.g. Samsung One UI). A channel's importance is
      // immutable once created, so this lives under a fresh id (the old CHANNEL_MIN is dropped).
      nm.deleteNotificationChannel("linktomac_min")
      nm.createNotificationChannel(
        NotificationChannel(CHANNEL_HIDDEN, "Link to macOS (icon hidden)", NotificationManager.IMPORTANCE_NONE)
      )
    }
    val notification = buildNotification("Device disconnected", "Waiting for connection…")
    if (Build.VERSION.SDK_INT >= 34) {
      startForeground(NOTIF_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
    } else {
      startForeground(NOTIF_ID, notification)
    }
  }

  private fun buildNotification(title: String, text: String): Notification {
    val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      Notification.Builder(this, if (getStatusNotificationVisible(this)) CHANNEL else CHANNEL_HIDDEN)
    } else {
      @Suppress("DEPRECATION") Notification.Builder(this)
    }
    return builder
      .setContentTitle(title)
      .setContentText(text)
      // Status-bar glyph: a tightly-cropped white silhouette of the app mark (res/drawable-*/
      // ic_stat_link.png), tinted by Android to the device theme. Cropped from the monochrome
      // adaptive icon, whose safe-zone padding made the bare mipmap render tiny in the bar.
      .setSmallIcon(R.drawable.ic_stat_link)
      .setOngoing(true)
      .addAction(sendClipboardAction())
      .build()
  }

  /**
   * "Send clipboard" on the sticky notification — the manual capture path that stays available
   * when the shell daemon is gone, and the only one that catches a *programmatic* copy (an
   * in-app "Copy link" button leaves no selection for the text-selection toolbar to hang off).
   *
   * The PendingIntent targets the Activity directly on purpose: Android 12+ bans notification
   * trampolines, so routing through a service or receiver to then launch the reader would be
   * dropped. Reading the clipboard needs real window focus, which is why it's an Activity at
   * all — see [ClipboardReadActivity].
   */
  private fun sendClipboardAction(): Notification.Action =
    Notification.Action.Builder(
      Icon.createWithResource(this, R.drawable.ic_stat_link),
      "Send clipboard",
      PendingIntent.getActivity(
        this,
        REQ_SEND_CLIPBOARD,
        Intent(this, ClipboardReadActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
      ),
    ).build()

  /** Whether the "grant SMS send access" alert has already been shown this process lifetime —
   *  avoids re-notifying on every subsequent reply attempt while the permission stays denied. */
  @Volatile private var smsSendAlertShown = false

  /** Heads-up notification prompting the user to grant SEND_SMS, shown the first time a Mac
   *  reply is blocked by the missing permission (requesting it needs an Activity, which this
   *  background service doesn't have — tapping the notification opens the app instead). */
  private fun postSmsSendPermissionAlert() {
    if (smsSendAlertShown) return
    smsSendAlertShown = true
    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      nm.createNotificationChannel(
        NotificationChannel(CHANNEL_SMS_ALERT, "Message replies", NotificationManager.IMPORTANCE_HIGH)
      )
    }
    val launchIntent = (packageManager.getLaunchIntentForPackage(packageName) ?: Intent())
      .setFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
    val contentIntent = PendingIntent.getActivity(
      this, 0, launchIntent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )
    val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      Notification.Builder(this, CHANNEL_SMS_ALERT)
    } else {
      @Suppress("DEPRECATION") Notification.Builder(this)
    }
    val notification = builder
      .setContentTitle("Reply couldn't be sent")
      .setContentText("Open Link to macOS to allow sending text messages")
      .setSmallIcon(R.drawable.ic_stat_link)
      .setAutoCancel(true)
      .setContentIntent(contentIntent)
      .build()
    nm.notify(SMS_ALERT_NOTIF_ID, notification)
  }

  /** Last peerOnline value shown in the notification; skips redundant notify() calls. */
  @Volatile private var notifiedPeerOnline: Boolean? = null

  /**
   * Re-post the notification with the current state. Needed right after POST_NOTIFICATIONS
   * is granted: the grant doesn't retroactively reveal a notification posted while denied.
   */
  fun refreshNotification() {
    val online = notifiedPeerOnline ?: false
    notifiedPeerOnline = null
    updateNotification(online)
  }

  /**
   * Switch the notification between the LOW (icon visible) and MIN (icon hidden) channels.
   * notify() can't move an existing notification to another channel, so re-enter the
   * foreground state with a freshly built one.
   */
  fun applyStatusNotificationVisibility() {
    val online = notifiedPeerOnline ?: false
    notifiedPeerOnline = null
    stopForeground(STOP_FOREGROUND_REMOVE)
    val name = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
      .getString("peerName", null) ?: "your Mac"
    val notification = if (online) {
      buildNotification("Device connected", "Your device has connected to $name")
    } else {
      buildNotification("Device disconnected", "Waiting to reconnect to $name")
    }
    if (Build.VERSION.SDK_INT >= 34) {
      startForeground(NOTIF_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
    } else {
      startForeground(NOTIF_ID, notification)
    }
    notifiedPeerOnline = online
  }

  /** Reflect the Mac's presence in the sticky foreground notification. */
  private fun updateNotification(peerOnline: Boolean) {
    if (notifiedPeerOnline == peerOnline) return
    notifiedPeerOnline = peerOnline
    val name = getSharedPreferences(PREFS, Context.MODE_PRIVATE)
      .getString("peerName", null) ?: "your Mac"
    val notification = if (peerOnline) {
      buildNotification("Device connected", "Your device has connected to $name")
    } else {
      buildNotification("Device disconnected", "Waiting to reconnect to $name")
    }
    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    nm.notify(NOTIF_ID, notification)
  }

  companion object {
    @Volatile
    var instance: ClipForegroundService? = null

    /** Received clip images older than this are reaped from cacheDir/clips on the next write
     *  (age-based so a paste target still decoding the previous URI isn't cut off mid-read). */
    private const val CLIP_FILE_REAP_MS = 30_000L
    private const val CHANNEL = "linktomac"
    private const val CHANNEL_HIDDEN = "linktomac_hidden"
    private const val CHANNEL_SMS_ALERT = "linktomac_sms_alert"
    private const val CHANNEL_FILE = "linktomac_file"
    /** Separate from [CHANNEL_FILE]: progress is a running status, not an event, so it gets its
     *  own LOW-importance channel and never alerts. */
    private const val CHANNEL_TRANSFER = "linktomac_transfer"
    /** cacheDir subfolder holding in-flight + just-completed inbound transfers. */
    private const val INBOX_DIR = "inbox"
    private const val NOTIF_ID = 1001
    private const val SMS_ALERT_NOTIF_ID = 1002
    /** First id for received-file notifications; each arrival takes the next one. */
    private const val FILE_NOTIF_ID_BASE = 2000

    /** Fixed id for the single, updated-in-place notification of a burst of received files. */
    private const val RECEIVED_NOTIF_ID = 1005

    /** Quiet gap that ends a burst. Generous: a big file over the relay can take this long on its own. */
    private const val RECEIVED_NOTIF_QUIET_MS = 30_000L
    /** Fixed ids for the two progress bars (one transfer per direction at a time: outbound is
     *  serialised on [shareExec], inbound is realistically one file). */
    private const val TRANSFER_OUT_NOTIF_ID = 1003
    private const val TRANSFER_IN_NOTIF_ID = 1004
    /** Minimum gap between progress updates. The notification manager rate-limits, and a LAN
     *  transfer can complete dozens of chunks a second. */
    private const val PROGRESS_THROTTLE_MS = 400L
    /** PendingIntent request code for the notification's "Send clipboard" action. */
    private const val REQ_SEND_CLIPBOARD = 1
    private const val REQ_CANCEL_TRANSFER = 2
    private const val EXTRA_PORT = "port"

    /** Start-intent action carrying a manually captured clip (see [submitClip]). */
    private const val ACTION_SUBMIT_CLIP = "expo.modules.selfadb.SUBMIT_CLIP"
    private const val EXTRA_TEXT = "text"

    /** Start-intent action carrying a share-sheet send (see [submitShare]). */
    private const val ACTION_SUBMIT_SHARE = "expo.modules.selfadb.SUBMIT_SHARE"

    /** Start-intent action behind the outgoing progress notification's Cancel button. */
    private const val ACTION_CANCEL_TRANSFER = "expo.modules.selfadb.CANCEL_TRANSFER"

    /** The same for a file arriving over QUIC (stage 2.9). */
    private const val ACTION_CANCEL_RECEIVE = "expo.modules.selfadb.CANCEL_RECEIVE"
    private const val ACTION_SUBMIT_PICK = "expo.modules.selfadb.SUBMIT_PICK"
    const val ACTION_CAST_DECLINE = "expo.modules.selfadb.CAST_DECLINE"
    private const val ACTION_CANCEL_WAITING = "expo.modules.selfadb.CANCEL_WAITING"
    private const val ACTION_RETRY_SEND = "expo.modules.selfadb.RETRY_SEND"

    /** Debug-only start-intent action: run the QUIC echo self-test (`--es tamper none|fp|tok`). */
    const val ACTION_QUIC_SELFTEST = "expo.modules.selfadb.QUIC_SELFTEST"
    const val ACTION_QUIC_STATUS = "expo.modules.selfadb.QUIC_STATUS"
    const val ACTION_LAN_DISCOVERY = "expo.modules.selfadb.LAN_DISCOVERY"
    const val ACTION_LAN_FORGET = "expo.modules.selfadb.LAN_FORGET"
    const val ACTION_LAN_STATUS = "expo.modules.selfadb.LAN_STATUS"
    const val ACTION_SEND_FILE = "expo.modules.selfadb.SEND_FILE"
    const val EXTRA_TAMPER = "tamper"
    private const val EXTRA_PICK_URIS = "pickUris"
    private const val EXTRA_TREE = "treeUri"
    private const val EXTRA_HISTORY_ID = "historyId"
    private const val EXTRA_PATHS = "paths"
    private const val EXTRA_URIS = "uris"
    private const val EXTRA_SIZES = "sizes"
    private const val EXTRA_NAMES = "names"
    private const val EXTRA_MIMES = "mimes"
    private const val EXTRA_DISP = "disp"

    /**
     * Hand a manually captured clip to the service, starting it if the process came back
     * without it. Always goes through a start-intent rather than [instance] so there is one
     * code path whether or not the service is already up. Safe from an Activity: Android 12+
     * only blocks FGS starts from the *background*, and every caller is on screen.
     */
    fun submitClip(ctx: Context, text: String) {
      val intent = Intent(ctx, ClipForegroundService::class.java)
        .setAction(ACTION_SUBMIT_CLIP)
        .putExtra(EXTRA_TEXT, text)
      ContextCompat.startForegroundService(ctx, intent)
    }

    /** Send what [PickActivity] picked: files, or a folder (its tree URI). The grants are persistent. */
    fun submitPick(ctx: Context, uris: List<Uri>, tree: Uri?) {
      val intent = Intent(ctx, ClipForegroundService::class.java)
        .setAction(ACTION_SUBMIT_PICK)
        .putStringArrayListExtra(EXTRA_PICK_URIS, ArrayList(uris.map { it.toString() }))
        .putExtra(EXTRA_TREE, tree?.toString())
      ContextCompat.startForegroundService(ctx, intent)
    }

    /** Retry a failed or cancelled picker send (a resume, if the Mac still holds the partial). */
    fun retrySend(ctx: Context, historyId: String) {
      ContextCompat.startForegroundService(
        ctx,
        Intent(ctx, ClipForegroundService::class.java).setAction(ACTION_RETRY_SEND).putExtra(EXTRA_HISTORY_ID, historyId),
      )
    }

    /** Give up on a file that waits for the LAN (the row becomes cancelled). */
    fun cancelWaiting(ctx: Context, historyId: String) {
      ContextCompat.startForegroundService(
        ctx,
        Intent(ctx, ClipForegroundService::class.java).setAction(ACTION_CANCEL_WAITING).putExtra(EXTRA_HISTORY_ID, historyId),
      )
    }

    /** The half-received files the Files screen lists as "Incomplete" (stage 2.9). Empty while the service is down. */
    fun partialFiles(): List<Map<String, Any?>> =
      instance?.quicFileReceiver?.partials().orEmpty().map {
        mapOf("id" to it.id, "name" to it.name, "dir" to it.dir, "held" to it.bytesHeld.toDouble(), "size" to it.total.toDouble(), "ts" to it.lastMs.toDouble())
      }

    /** Delete one of them; false when it is gone or arriving right now. */
    fun clearPartialFile(id: String): Boolean = instance?.quicFileReceiver?.discard(id) ?: false

    /** Stop the outgoing batch — the same thing the notification's Cancel button does. */
    fun cancelTransfer(ctx: Context) {
      ContextCompat.startForegroundService(
        ctx,
        Intent(ctx, ClipForegroundService::class.java).setAction(ACTION_CANCEL_TRANSFER),
      )
    }

    /**
     * Hand a share-sheet payload to the service: one or many files, sent in order as one batch.
     * Small files arrive staged in our own cache ([ShareActivity] has to copy them anyway — its URI
     * grant dies with the activity); a large one is passed as its content URI with a read grant on
     * this very intent, so the service streams it instead of copying it first. The service deletes
     * every staged copy when the send finishes, however it finishes.
     */
    fun submitShare(ctx: Context, refs: List<ShareRef>, disp: String) {
      val clip = ClipData.newRawUri("files", refs.first().uri)
      refs.drop(1).forEach { clip.addItem(ClipData.Item(it.uri)) }
      val intent = Intent(ctx, ClipForegroundService::class.java)
        .setAction(ACTION_SUBMIT_SHARE)
        .putStringArrayListExtra(EXTRA_PATHS, ArrayList(refs.map { it.path }))
        .putStringArrayListExtra(EXTRA_URIS, ArrayList(refs.map { it.uri.toString() }))
        .putStringArrayListExtra(EXTRA_NAMES, ArrayList(refs.map { it.name }))
        .putStringArrayListExtra(EXTRA_MIMES, ArrayList(refs.map { it.mime }))
        .putExtra(EXTRA_SIZES, refs.map { it.size }.toLongArray())
        .putExtra(EXTRA_DISP, disp)
      // The grant that lets the service read a URI we did NOT stage: it rides on this intent.
      intent.clipData = clip
      intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
      ContextCompat.startForegroundService(ctx, intent)
    }

    private const val PREFS = "linktomac_relay"
    private const val PREF_LAST_LAN = "lastLanAddr"
    private const val PREF_DEBUG_NO_MDNS = "debugNoMdns"
    // Separate prefs file: clearConfig() wipes PREFS on unpair, UI settings must survive that.
    private const val PREFS_UI = "linktomac_ui"
    private const val KEY_STATUS_NOTIF_VISIBLE = "statusNotifVisible"
    private const val KEY_NOTIFICATION_FORWARDING = "notificationForwarding"
    private const val KEY_NOTIF_FILTER_MODE = "notifFilterMode"
    private const val KEY_NOTIF_INCLUDE_PKGS = "notifIncludePkgs"
    private const val KEY_NOTIF_EXCLUDE_PKGS = "notifExcludePkgs"
    private const val KEY_SMS_FORWARDING = "smsForwarding"
    private const val KEY_MEDIA_FORWARDING = "mediaForwarding"
    private const val KEY_PROXIMITY_ADVERTISE = "proximityAdvertise"
    /** The Mac's device name, learned from its `stat` frames — see [rememberMacName]. */
    private const val KEY_MAC_NAME = "macName"

    private const val KEY_DAEMON_SECRET = "daemonSecret"
    private const val KEY_CLIP_PORT = "clipPort"
    /** How long a write stamp lives before it can no longer suppress an echo. */
    private const val ECHO_WINDOW_MS = 10_000L
    /** Raw image budget before sealing: ~700 KB → ~960 KB frame after base64, under the relay's
     *  1 MiB cap. Same budget as the Mac's `ImagePrep`; bump both with `MAX_PAYLOAD_BYTES`. */
    private const val RAW_IMAGE_BUDGET = 700 * 1024
    /** (scale, JPEG quality) ladder for fitting an oversize image; first output under budget wins.
     *  The last two steps exist for the share sheet: a full-frame camera photo is still well over
     *  budget at half scale, and stopping there would reject the most common thing a user shares. */
    private val IMAGE_FIT_STEPS =
      listOf(1.0f to 0.8f, 0.7f to 0.7f, 0.5f to 0.5f, 0.35f to 0.5f, 0.25f to 0.4f)

    /** Pixel ceiling for [decodeBounded]: 4 MP is ~16 MB as ARGB_8888, plenty for something that
     *  is about to be squeezed under [RAW_IMAGE_BUDGET] anyway. */
    private const val MAX_DECODE_PIXELS = 4L * 1024 * 1024

    /** Biggest source file the clipboard path will read whole (it decodes from a ByteArray).
     *  Anything larger belongs on the "Send as a File" path, which streams. */
    private const val MAX_CLIPBOARD_SOURCE_BYTES = 32L * 1024 * 1024

    /** Chunks allowed in flight unacknowledged. At ~853 KB on the wire each, four keeps the
     *  relay's per-peer buffer near 3 MB — comfortably under the 8 MiB at which it hangs up. */
    private const val ACK_WINDOW = 4

    /** How long one chunk may go unacknowledged before the transfer is declared dead. Generous:
     *  it covers a relay reconnect, not just a slow link. */
    private const val ACK_TIMEOUT_MS = 30_000L

    /** Minimum gap between chunk sends ON THE RELAY: 8 frames/s against the relay's 120-per-10 s
     *  per-connection limit, leaving headroom for `stat`/ping traffic and for the Mac's ack
     *  stream, which is counted against *its* connection at the same rate. Coupled to the relay's
     *  `RATE_LIMIT_MSGS`/`RATE_LIMIT_WINDOW_MS` — revisit this if either moves. It costs nothing
     *  real: 8 x 640 KiB is ~5 MB/s, far above any relay link. */
    private const val RELAY_CHUNK_INTERVAL_MS = 125L

    private const val NOT_CONNECTED = "Your Mac isn't connected"

    /** The reason [sendAsFile] gives when acks stop coming — also what ends a whole batch early. */
    private const val MAC_STOPPED = "Your Mac stopped responding"

    /** What [sendAsFile] returns (and what a cancelled [Transfer] records) when the user pressed
     *  Cancel — never shown as a failure, it ends the batch quietly. */
    private const val CANCELLED = "Cancelled"

    /** Not a failure (stage 2.8): the file is too big for the relay and continues when the LAN is back. */
    private const val WAITING = "Waiting for local network"


    // Direct Share ids + categories. The categories must match res/xml/selfadb_shortcuts.xml
    // exactly or the system refuses to use the shortcut as a share target.
    private const val SHORTCUT_CLIPBOARD = "share-clipboard"
    private const val SHORTCUT_FILE = "share-file"
    private const val CATEGORY_CLIPBOARD = "expo.modules.selfadb.category.CLIPBOARD"
    private const val CATEGORY_FILE = "expo.modules.selfadb.category.FILE"
    const val DEFAULT_PORT = 53123

    /** The daemon port this install actually runs on (per-variant; JS passes it to autoStart).
     *  Persisted in PREFS_UI so START_STICKY restarts and adb-free liveness checks agree with
     *  the JS-chosen port instead of assuming [DEFAULT_PORT]. */
    /** The paired Mac's name, or null before its first `stat` arrives. */
    fun getMacName(ctx: Context): String? =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).getString(KEY_MAC_NAME, null)

    /** A relay pairing is stored — there is a link to restore (see [PackageReplacedReceiver]). */
    fun isConfigured(ctx: Context): Boolean =
      ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString("room", null) != null

    fun getClipPort(ctx: Context): Int =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getInt(KEY_CLIP_PORT, DEFAULT_PORT)

    private fun setClipPort(ctx: Context, port: Int) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putInt(KEY_CLIP_PORT, port)
        .apply()
    }

    /** The bridge-auth secret the daemon was launched with (null = never launched an
     *  auth-aware daemon). Lives in PREFS_UI, NOT PREFS: an unpair wipes PREFS but must not
     *  orphan the still-running daemon, whose expected secret can't change until relaunch. */
    fun getDaemonSecret(ctx: Context): String? =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getString(KEY_DAEMON_SECRET, null)

    /** Returns the persisted secret, minting + persisting a fresh 32-byte one if absent.
     *  Called only from the daemon launch path so the persisted value always matches what
     *  the running daemon expects. */
    fun getOrCreateDaemonSecret(ctx: Context): String {
      getDaemonSecret(ctx)?.let { return it }
      val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
      val secret = Base64.encodeToString(bytes, Base64.NO_WRAP)
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putString(KEY_DAEMON_SECRET, secret)
        .apply()
      return secret
    }

    /** Whether the foreground notification should show a status-bar icon (default true). */
    fun getStatusNotificationVisible(ctx: Context): Boolean =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getBoolean(KEY_STATUS_NOTIF_VISIBLE, true)

    fun setStatusNotificationVisible(ctx: Context, visible: Boolean) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putBoolean(KEY_STATUS_NOTIF_VISIBLE, visible)
        .apply()
    }

    /** Whether mirroring device notifications to the Mac is enabled (default true). Gates
     *  [NotificationListener] independently of the system "Notification access" grant, so the
     *  user can pause mirroring without revoking access. Persisted in PREFS_UI (survives unpair). */
    fun getNotificationForwarding(ctx: Context): Boolean =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getBoolean(KEY_NOTIFICATION_FORWARDING, true)

    fun setNotificationForwarding(ctx: Context, enabled: Boolean) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putBoolean(KEY_NOTIFICATION_FORWARDING, enabled)
        .apply()
    }

    /** Per-app notification-mirroring filter mode: "exclude" (default — mirror every app except
     *  [getNotifExcludePkgs]) or "include" (mirror ONLY [getNotifIncludePkgs]). Each mode keeps
     *  its own package set so flipping modes doesn't lose the other's selection. Read live by
     *  [NotificationListener] on every post; persisted in PREFS_UI (survives unpair). */
    fun getNotifFilterMode(ctx: Context): String =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getString(KEY_NOTIF_FILTER_MODE, "exclude") ?: "exclude"

    fun setNotifFilterMode(ctx: Context, mode: String) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putString(KEY_NOTIF_FILTER_MODE, if (mode == "include") "include" else "exclude")
        .apply()
    }

    /** Packages mirrored when the filter mode is "include" (empty = mirror nothing). */
    fun getNotifIncludePkgs(ctx: Context): Set<String> =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getStringSet(KEY_NOTIF_INCLUDE_PKGS, emptySet())?.toSet() ?: emptySet()

    /** Packages NOT mirrored when the filter mode is "exclude" (empty = mirror everything —
     *  the pre-filter behavior, so existing installs are unaffected). */
    fun getNotifExcludePkgs(ctx: Context): Set<String> =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getStringSet(KEY_NOTIF_EXCLUDE_PKGS, emptySet())?.toSet() ?: emptySet()

    // Fresh HashSet copies on write: SharedPreferences treats a getStringSet() result as its own
    // consistent-state object — persisting a mutated or reused instance is undefined behavior.
    fun setNotifAppFilter(ctx: Context, mode: String, include: Collection<String>, exclude: Collection<String>) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putString(KEY_NOTIF_FILTER_MODE, if (mode == "include") "include" else "exclude")
        .putStringSet(KEY_NOTIF_INCLUDE_PKGS, HashSet(include))
        .putStringSet(KEY_NOTIF_EXCLUDE_PKGS, HashSet(exclude))
        .apply()
    }

    /** Whether mirroring SMS messages to the Mac is enabled (default true). The real gate is the
     *  READ_SMS runtime grant; this is the soft pause. Persisted in PREFS_UI (survives unpair). */
    fun getSmsForwarding(ctx: Context): Boolean =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getBoolean(KEY_SMS_FORWARDING, true)

    fun setSmsForwarding(ctx: Context, enabled: Boolean) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putBoolean(KEY_SMS_FORWARDING, enabled)
        .apply()
    }

    /** Whether the phone's now-playing media is mirrored to the Mac (default **false**: what you
     *  listen to is personal, so it is opt-in). Persisted in PREFS_UI (survives unpair). */
    fun getMediaForwarding(ctx: Context): Boolean =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getBoolean(KEY_MEDIA_FORWARDING, false)

    fun setMediaForwarding(ctx: Context, enabled: Boolean) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putBoolean(KEY_MEDIA_FORWARDING, enabled)
        .apply()
    }

    /** Whether the BLE presence beacon is enabled (default false = not advertising). */
    fun getProximityAdvertise(ctx: Context): Boolean =
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE)
        .getBoolean(KEY_PROXIMITY_ADVERTISE, false)

    fun setProximityAdvertiseEnabled(ctx: Context, enabled: Boolean) {
      ctx.getSharedPreferences(PREFS_UI, Context.MODE_PRIVATE).edit()
        .putBoolean(KEY_PROXIMITY_ADVERTISE, enabled)
        .apply()
    }

    /** Persist connection config so the service (incl. a START_STICKY restart) can connect. */
    fun saveConfig(
      ctx: Context, url: String, token: String, room: String, key: String, peerName: String?,
      lanEnabled: Boolean, lanPort: Int, lanHost: String?,
    ) {
      if (ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString("room", null).let { it != null && it != room }) dropWaiting(ctx)
      ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        .putString("url", url)
        .putString("token", token)
        .putString("room", room)
        .putString("key", key)
        .putString("peerName", peerName)
        .putBoolean("lanEnabled", lanEnabled)
        .putInt("lanPort", lanPort)
        .putString("lanHost", lanHost)
        .apply()
    }

    /** The pairing is gone or another one took its place: a file that waited for the old Mac must never go to a new one by itself. */
    private fun dropWaiting(ctx: Context) {
      FileHistory.list(ctx).filter { it.status == HistoryEntry.WAIT_FOR_LAN }.forEach { FileHistory.record(ctx, it.copy(status = "cancelled")) }
    }

    /** Forget the persisted relay config (unpair); safe to call with the service down. */
    fun clearConfig(ctx: Context) {
      dropWaiting(ctx)
      ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().clear().apply()
    }

    /**
     * Bring the service up (idempotent — `onStartCommand` reconnects from the persisted
     * config). Called on every app launch *before* any ADB work and again on a relay-config
     * push, because everything this service owns except clipboard *capture* works without ADB.
     */
    fun start(ctx: Context, port: Int) {
      val intent = Intent(ctx, ClipForegroundService::class.java).putExtra(EXTRA_PORT, port)
      try {
        ContextCompat.startForegroundService(ctx, intent)
      } catch (e: Exception) {
        // Android 12+ refuses an FGS start from the background. Every caller is on a
        // foreground path, so this only fires in corner cases (the app dying mid-call) —
        // log it instead of taking the process down; START_STICKY recovers on the next launch.
        ClipBus.log("service start refused (${e.message})")
      }
    }

    fun stop(ctx: Context) {
      ctx.stopService(Intent(ctx, ClipForegroundService::class.java))
    }
  }
}
