package expo.modules.selfadb.quic

import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/** What the manager needs from the Rust client: [QuicCore] in the app, a fake in the JVM tests. */
interface QuicTransport {
  fun connect(host: String, port: Int, fpHex: String, tokB64: String, events: QuicEvents): ConnectResult
  fun sessionWrite(handle: Long, line: String): Boolean
  fun sendDatagram(handle: Long, bytes: ByteArray): Boolean
  fun openUni(handle: Long, channel: QuicChannel): Long?
  fun streamWrite(handle: Long, id: Long, bytes: ByteArray): Boolean
  fun streamFinish(handle: Long, id: Long): Boolean
  fun sendFrame(handle: Long, channel: QuicChannel, data: ByteBuffer, ptsUs: Long, config: EncoderConfig?): Boolean
  fun limitVideo(handle: Long, wish: VideoWish): Boolean
  fun fileDecide(handle: Long, key: Long, have: Long, fd: Int, err: Int): Boolean
  fun fileFinish(handle: Long, key: Long, err: Int): Boolean
  fun sendTestFile(handle: Long, size: Long, id: String, name: String): Boolean
  fun sendFile(handle: Long, key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long, fd: Int): SendStart
  fun cancelFile(handle: Long, key: Long): Boolean
  fun cancelReceive(handle: Long, key: Long): Boolean
  fun close(handle: Long, code: Int)
}

object QuicCoreTransport : QuicTransport {
  override fun connect(host: String, port: Int, fpHex: String, tokB64: String, events: QuicEvents) = QuicCore.connect(host, port, fpHex, tokB64, events)
  override fun sessionWrite(handle: Long, line: String) = QuicCore.sessionWrite(handle, line)
  override fun sendDatagram(handle: Long, bytes: ByteArray) = QuicCore.sendDatagram(handle, bytes)
  override fun openUni(handle: Long, channel: QuicChannel) = QuicCore.openUni(handle, channel)
  override fun streamWrite(handle: Long, id: Long, bytes: ByteArray) = QuicCore.streamWrite(handle, id, bytes)
  override fun streamFinish(handle: Long, id: Long) = QuicCore.streamFinish(handle, id)
  override fun sendFrame(handle: Long, channel: QuicChannel, data: ByteBuffer, ptsUs: Long, config: EncoderConfig?) =
    QuicCore.sendFrame(handle, channel, data, ptsUs, config)
  override fun limitVideo(handle: Long, wish: VideoWish) = QuicCore.limitVideo(handle, wish)
  override fun fileDecide(handle: Long, key: Long, have: Long, fd: Int, err: Int) = QuicCore.fileDecide(handle, key, have, fd, err)
  override fun fileFinish(handle: Long, key: Long, err: Int) = QuicCore.fileFinish(handle, key, err)
  override fun sendTestFile(handle: Long, size: Long, id: String, name: String) = QuicCore.sendTestFile(handle, size, id, name)
  override fun sendFile(handle: Long, key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long, fd: Int) =
    QuicCore.sendFile(handle, key, id, name, dir, mime, size, mtime, fd)
  override fun cancelFile(handle: Long, key: Long) = QuicCore.cancelFile(handle, key)
  override fun cancelReceive(handle: Long, key: Long) = QuicCore.cancelReceive(handle, key)
  override fun close(handle: Long, code: Int) = QuicCore.close(handle, code)
}

/**
 * The host of the phone's QUIC session (plan stage 1.7): feeds the Mac's actions and the Rust client's events into the pure rules
 * ([QuicSession]) and carries the returned effects out (send a `cmd`, start or close the client). Everything runs on ONE thread
 * ([post]), which is also the thread the Rust client's events are handed to, so the session never sees two things at once.
 *
 * **Logging:** only fixed words and error names. The Mac's address, the port, the fingerprint, the token and the session id are in
 * memory for as long as they are needed and never in a log line (`QuicManagerTest` checks that).
 */
class QuicManager(
  private val transport: QuicTransport,
  private val sendAction: (QuicAction) -> Unit,
  /** The Mac's address while the LAN link is up, else null. In memory only. */
  private val lanHost: () -> String?,
  private val onLan: () -> Boolean,
  supportedKinds: Set<QuicKind>,
  autoAcceptKinds: Set<QuicKind> = emptySet(),
  consentKinds: Set<QuicKind> = emptySet(),
  private val log: (String) -> Unit,
  private val post: (Runnable) -> Unit,
  private val ticker: Ticker,
  private val now: () -> Long,
  /** Runs a task later, on any thread: closing a client that is no longer ours. */
  private val later: (Long, Runnable) -> Unit = { _, task -> task.run() },
) : QuicEvents, QuicFileEvents, FileLink, FileOut {
  interface Ticker {
    fun schedule(delayMs: Long, task: Runnable)
    fun cancel()
  }

  private val session = QuicSession(QuicSession.Config(supportedKinds = supportedKinds, autoAcceptKinds = autoAcceptKinds, consentKinds = consentKinds))

  @Volatile var state: QuicSession.State = QuicSession.State.Idle
    private set

  /** Sees every client event after the manager did (the debug self-test listens here). Called on the manager's thread. */
  @Volatile var tap: QuicEvents? = null

  /** Where the file streams the Mac starts go (stage 2.3). Called on the Rust client's thread: the target hands the work to its own executor. */
  @Volatile var files: QuicFileEvents? = null

  /** Told, on the manager's thread, when a request FROM THE MAC was accepted (and which kind): the debug echo check starts from here. */
  @Volatile var onMacRequestAccepted: ((QuicKind) -> Unit)? = null

  /** The Mac asks for something the user must agree to (stage 3.2), and that question being over. On the manager's thread. */
  @Volatile var onAskUser: ((QuicKind) -> Unit)? = null
  @Volatile var onStopAsking: (() -> Unit)? = null

  /** The session the Mac asked the screen for is open: the picture may start, as the Mac would like it (stage 3.3). On the manager's thread. */
  @Volatile var onCastConnected: ((VideoWish) -> Unit)? = null

  /** A session the Mac asked the screen for is over (stage 3.2). Apart from [onEnded], which the debug self-test takes for itself. */
  @Volatile var onCastEnded: (() -> Unit)? = null

  /** What the session that is running, or the last one, was opened for when the MAC asked for it; null when this side asked. */
  @Volatile var requestedByMac: QuicKind? = null
    private set

  /** Debug only: changes what is handed to the client (the device self-test flips one character of the fingerprint or the token). */
  @Volatile var tamper: ((QuicSession.Effect.Connect) -> QuicSession.Effect.Connect)? = null

  /**
   * What happened, as a plain sentence for a developer screen (stage 1.8; the real UX comes with stage 2): "needs the same Wi-Fi", "the Mac
   * never answered (an older Mac?)" … Fixed sentences only: never the address, port, fingerprint, token or session id.
   */
  @Volatile var lastOutcome: String? = null
    private set

  /** The link's numbers while a session is open (stage 1.9: the diagnostics report). Only counts and milliseconds, nothing about who or where. */
  data class LinkStats(val rttMs: Long, val lostPackets: Long, val congestionEvents: Long)

  /** The latest [LinkStats] while the session is open, else null. */
  @Volatile var stats: LinkStats? = null
    private set

  /** Told once, on the manager's thread, when a session ENDS (for whatever reason). */
  @Volatile var onEnded: ((QuicSession.End) -> Unit)? = null
  private var endReported = false

  /** Where the verdicts and progress of the files THIS side sends go (stage 2.5). Called on the Rust client's thread. */
  @Volatile var outbound: QuicFileOutEvents? = null

  @Volatile private var handle = 0L

  /** Callers of [ensureFileSession] still waiting for a session; touched only on the manager's thread. */
  private val sessionWaiters = ArrayList<java.util.concurrent.CompletableFuture<Boolean>>()

  private val tickTask = Runnable { post { run(session.tick(now())) } }

  // ---- from the app ----

  /** A parsed `q.*` action from the Mac. */
  fun handle(action: QuicAction) = post { run(session.receive(action, lanHost(), onLan(), now())) }

  /**
   * Debug: ask the Mac for an `echo` session. When it cannot be made the reason is the outcome and nobody is asked. [force] skips the
   * link check so the request is sent anyway (the device test uses it to see a Mac refuse over the relay, or an old Mac ignore it).
   */
  fun requestEcho(force: Boolean = false) = post {
    val refusal = if (force) null else session.localRequestRefusal(QuicKind.ECHO, onLan())
    if (refusal != null) {
      lastOutcome = refusalSentence(refusal)
    } else {
      run(session.request(QuicKind.ECHO, UUID.randomUUID().toString(), force || onLan(), now()))
    }
  }

  /** The user's answer to the Mac's request. [tooLate] runs (on the manager's thread) when nobody waits for it any more. */
  fun userAnswered(yes: Boolean, tooLate: () -> Unit = {}) = post {
    val effects = session.userAnswered(yes, now())
    if (effects != null) run(effects)
    val accepted = effects?.any { it is QuicSession.Effect.SendAction && it.action is QuicAction.Accept } == true
    if (yes && !accepted) tooLate()
  }

  /** The phone ends the session (the user, Unpair). */
  fun end() = post { run(session.end(now())) }

  /** The LAN-direct link went away (Wi-Fi off, the Mac left the LAN): a session needs it. */
  fun linkLost() = post { run(session.linkLost(now())) }

  fun shutdown() {
    end()
    ticker.cancel()
  }

  // ---- on the open session (any thread; they only queue work) ----

  fun sendSessionLine(line: String): Boolean = handle != 0L && transport.sessionWrite(handle, line)

  fun sendDatagram(bytes: ByteArray): Boolean = handle != 0L && transport.sendDatagram(handle, bytes)

  fun openUni(channel: QuicChannel): Long? = if (handle != 0L) transport.openUni(handle, channel) else null

  fun streamWrite(id: Long, bytes: ByteArray): Boolean = handle != 0L && transport.streamWrite(handle, id, bytes)

  fun streamFinish(id: Long): Boolean = handle != 0L && transport.streamFinish(handle, id)

  /** One frame of this screen (stage 3.4), from the encoder's thread. See [QuicCore.sendFrame]. */
  fun sendFrame(data: ByteBuffer, ptsUs: Long, config: EncoderConfig?): Boolean =
    handle != 0L && transport.sendFrame(handle, QuicChannel.SCREEN, data, ptsUs, config)

  /** Told when the encoder is to deliver a key frame (stage 3.4). On the manager's thread. */
  @Volatile var onKeyFrameWanted: (() -> Unit)? = null
  private var leftOut = 0L

  /** Told how the encoder should work from now on (stage 3.5). On the manager's thread. */
  @Volatile var onEncodeAs: ((VideoWish) -> Unit)? = null

  /** Debug (`VideoSynth`): the quality rules without a picture. */
  internal fun limitVideo(wish: VideoWish): Boolean = handle != 0L && transport.limitVideo(handle, wish)

  /** What the Mac wishes the picture to be right now: from its request, then from every `WISH` line. */
  private var wish = VideoWish()

  // ---- the debug test sender (stage 2.4): the phone pushes a pattern file to the Mac ----

  /**
   * DEBUG AID: sends the Mac a test file over the open session (see [QuicCore.sendTestFile]). The verdict is logged by [onTestFileSent] as fixed
   * words and numbers (`quic-file-push: SENT ok have=… ms=…` / `SENT err <code>`); neither the id nor the name is ever logged.
   */
  fun debugSendTestFile(size: Long, id: String): Boolean = handle != 0L && transport.sendTestFile(handle, size, id, "push-$id.bin")

  override fun onTestFileSent(ok: Boolean, have: Long, ms: Long, code: Int) {
    val word = QuicFileStream.WireError.values().firstOrNull { it.number == code }?.wire
    log(
      when {
        ok -> "quic-file-push: SENT ok have=$have ms=$ms"
        word != null -> "quic-file-push: SENT err $word"
        else -> "quic-file-push: SENT err broken"
      },
    )
  }

  // ---- files this side sends (stage 2.5) ----

  override fun ensureFileSession(timeoutMs: Long): Boolean {
    if (state == QuicSession.State.Connected) return true
    val future = java.util.concurrent.CompletableFuture<Boolean>()
    post {
      if (state == QuicSession.State.Connected) {
        future.complete(true)
      } else {
        sessionWaiters += future
        val inProgress = state == QuicSession.State.AwaitingOffer || state == QuicSession.State.Connecting
        if (!inProgress) {
          val refusal = session.localRequestRefusal(QuicKind.FILE, onLan())
          if (refusal != null) {
            lastOutcome = refusalSentence(refusal)
            resolveSessionWaiters(false)
          } else {
            run(session.request(QuicKind.FILE, UUID.randomUUID().toString(), onLan(), now()))
          }
        }
      }
    }
    return try {
      future.get(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS)
    } catch (e: java.util.concurrent.TimeoutException) {
      false
    } catch (e: java.util.concurrent.ExecutionException) {
      false
    }
  }

  private fun resolveSessionWaiters(result: Boolean) {
    sessionWaiters.forEach { it.complete(result) }
    sessionWaiters.clear()
  }

  override fun sendFile(key: Long, header: QuicFileStream.Header, fd: Int): SendStart {
    val current = handle
    if (current == 0L) return SendStart.NOT_REACHED
    return transport.sendFile(current, key, header.id, header.name, header.dir, header.mime, header.size, header.mtime, fd)
  }

  override fun cancelFile(key: Long): Boolean = handle != 0L && transport.cancelFile(handle, key)

  override fun onFileProgress(key: Long, done: Long) {
    outbound?.onFileProgress(key, done)
  }

  override fun onFileSent(key: Long, kind: Int, have: Long, ms: Long, code: Int) {
    outbound?.onFileSent(key, kind, have, ms, code)
  }

  // ---- files the Mac pushes (stage 2.3): the events go straight to `files`, the answers go to the core ----

  override fun onFileOffer(key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long) {
    files?.onFileOffer(key, id, name, dir, mime, size, mtime)
  }

  override fun onFileWritten(key: Long) {
    files?.onFileWritten(key)
  }

  override fun onFileFailed(key: Long, code: Int) {
    files?.onFileFailed(key, code)
  }

  override fun onFileReceiveProgress(key: Long, done: Long) {
    files?.onFileReceiveProgress(key, done)
  }

  override fun cancel(key: Long): Boolean = handle != 0L && transport.cancelReceive(handle, key)

  override fun decide(key: Long, have: Long, fd: Int, err: Int): FileAnswer {
    val current = handle
    if (current == 0L) return FileAnswer.NO_LINK // never reached the core: the caller still owns the descriptor
    return if (transport.fileDecide(current, key, have, fd, err)) FileAnswer.DELIVERED else FileAnswer.LATE
  }

  override fun finish(key: Long, err: Int): Boolean = handle != 0L && transport.fileFinish(handle, key, err)

  // ---- carrying the effects out ----

  private fun run(effects: List<QuicSession.Effect>) {
    for (effect in effects) {
      when (effect) {
        is QuicSession.Effect.SendAction -> {
          sendAction(effect.action)
          log("quic: ${nameOf(effect.action)} sent")
          if (effect.action is QuicAction.Accept) session.requestedByMac?.let { onMacRequestAccepted?.invoke(it) }
        }
        is QuicSession.Effect.Connect -> connect(tamper?.invoke(effect) ?: effect)
        is QuicSession.Effect.Close -> {
          val open = handle
          handle = 0L
          if (open != 0L) {
            if (effect.afterMs > 0) later(effect.afterMs) { transport.close(open, effect.code) } else transport.close(open, effect.code)
          }
          log("quic: session closed")
        }
        is QuicSession.Effect.AskUser -> {
          log("quic: asking the user")
          onAskUser?.invoke(effect.kind)
        }
        QuicSession.Effect.StopAsking -> onStopAsking?.invoke()
      }
    }
    val opened = session.state == QuicSession.State.Connected && state != QuicSession.State.Connected
    state = session.state
    requestedByMac = session.requestedByMac
    if (opened && requestedByMac == QuicKind.CAST) {
      wish = session.requestedVideo ?: VideoWish()
      onCastConnected?.invoke(wish)
      transport.limitVideo(handle, wish)
    }
    if (state != QuicSession.State.Connected) stats = null
    describe(state)?.let { lastOutcome = it }
    // A caller waiting for a session hears the end of the wait: open (true) or over before it opened (false).
    if (state == QuicSession.State.Connected) resolveSessionWaiters(true) else if (state is QuicSession.State.Ended) resolveSessionWaiters(false)
    val ended = state
    if (ended is QuicSession.State.Ended) {
      if (!endReported) {
        endReported = true
        onEnded?.invoke(ended.end)
        if (requestedByMac == QuicKind.CAST) onCastEnded?.invoke()
      }
    } else {
      endReported = false
    }
    ticker.cancel()
    session.nextDeadlineMs?.let { ticker.schedule(maxOf(0L, it - now()), tickTask) }
  }

  private fun connect(c: QuicSession.Effect.Connect) {
    when (val result = transport.connect(c.host, c.port, c.fp, c.tok, this)) {
      is ConnectResult.Started -> {
        handle = result.handle
        log("quic: connecting")
      }
      is ConnectResult.Refused -> {
        log("quic: connect refused (${result.reason})")
        run(session.failed(QuicError.Internal, now()))
      }
    }
  }

  private fun refusalSentence(reason: QuicRejectReason) = when (reason) {
    QuicRejectReason.RELAY -> "needs the same Wi-Fi (the LAN-direct link)"
    QuicRejectReason.BUSY -> "another QUIC session is already running"
    QuicRejectReason.UNSUPPORTED -> "this kind of session is not available"
    QuicRejectReason.DENIED -> "refused"
    QuicRejectReason.TIMEOUT -> "refused (timed out)"
  }

  private fun describe(state: QuicSession.State): String? = when (state) {
    QuicSession.State.Idle -> null
    QuicSession.State.AwaitingUser -> "waiting for the user"
    QuicSession.State.AwaitingOffer -> "waiting for the Mac's offer"
    QuicSession.State.Connecting -> "connecting"
    QuicSession.State.Connected -> "connected"
    is QuicSession.State.Ended -> when (val end = state.end) {
      QuicSession.End.PeerEnded -> "ended by the Mac"
      is QuicSession.End.PeerRejected -> when (end.reason) {
        QuicRejectReason.RELAY -> "needs the same Wi-Fi (the Mac refused: not on the LAN)"
        QuicRejectReason.UNSUPPORTED -> "the Mac does not offer this kind of session"
        QuicRejectReason.BUSY -> "the Mac is busy with another session"
        QuicRejectReason.DENIED -> "the Mac's user refused"
        QuicRejectReason.TIMEOUT -> "the Mac timed out"
      }
      QuicSession.End.LocalEnded -> "ended here"
      QuicSession.End.UserDeclined -> "declined here"
      QuicSession.End.UserTimeout -> "nobody answered here in time"
      QuicSession.End.OfferTimeout -> "the Mac never answered (an older Mac?)"
      QuicSession.End.ConnectTimeout -> "could not connect in time"
      QuicSession.End.NoAddress -> "no LAN address for the Mac"
      is QuicSession.End.Failed -> failedSentence(end.error)
      QuicSession.End.LinkLost -> "the connection was lost"
      QuicSession.End.LinkChanged -> "the LAN link went away"
    }
  }

  private fun failedSentence(error: QuicError) = when (error) {
    QuicError.FpMismatch -> "failed: FpMismatch"
    QuicError.TokenRejected -> "failed: TokenRejected"
    QuicError.Timeout -> "failed: Timeout"
    QuicError.LinkLost -> "failed: LinkLost"
    QuicError.Protocol -> "failed: Protocol"
    QuicError.Internal -> "failed: Internal"
    QuicError.NoCredit -> "failed: NoCredit"
  }

  /** One fixed sentence per error code: a log line may name a state, never be built from data. */
  private fun failedLine(error: QuicError) = when (error) {
    QuicError.FpMismatch -> "quic: failed FpMismatch"
    QuicError.TokenRejected -> "quic: failed TokenRejected"
    QuicError.Timeout -> "quic: failed Timeout"
    QuicError.LinkLost -> "quic: failed LinkLost"
    QuicError.Protocol -> "quic: failed Protocol"
    QuicError.Internal -> "quic: failed Internal"
    QuicError.NoCredit -> "quic: failed NoCredit"
  }

  private fun nameOf(action: QuicAction) = when (action) {
    is QuicAction.Request -> "request"
    is QuicAction.Accept -> "accept"
    is QuicAction.Offer -> "offer"
    is QuicAction.Reject -> "reject"
    is QuicAction.End -> "end"
  }

  // ---- QuicEvents: the Rust client's thread hands them over here ----

  override fun onConnected() = post {
    log("quic: connected")
    leftOut = 0L
    run(session.connected(now()))
    tap?.onConnected()
  }

  override fun onFailed(code: Int) = post {
    val error = QuicError.fromCode(code) ?: QuicError.Internal
    log(failedLine(error))
    run(session.failed(error, now()))
    tap?.onFailed(code)
  }

  override fun onPeerEnded() = post {
    log("quic: peer ended")
    run(session.peerEnded(now()))
    tap?.onPeerEnded()
  }

  override fun onClosed(code: Int) = post {
    if (code == QuicError.LinkLost.code) log("quic: link lost")
    if (code == QuicError.NoCredit.code) log("quic: the Mac takes no more frames")
    run(session.closed(code, now()))
    tap?.onClosed(code)
  }

  override fun onSessionLine(line: String) = post {
    val asked = if (requestedByMac == QuicKind.CAST && handle != 0L) VideoWish.fromLine(line) else null
    if (asked != null) {
      wish = asked
      transport.limitVideo(handle, asked)
    } else {
      tap?.onSessionLine(line)
    }
  }

  override fun onEncodeAs(kbps: Int, fps: Int, maxRes: Int) = post {
    onEncodeAs?.invoke(wish.copy(fps = fps, maxRes = maxRes, maxKbps = kbps))
  }

  override fun onKeyFrameWanted(leftOut: Long) = post {
    // Once per time the link fell behind, not once per question.
    if (leftOut > this.leftOut) log("video: the link fell behind, ${leftOut - this.leftOut} frames left out")
    this.leftOut = leftOut
    onKeyFrameWanted?.invoke()
  }

  override fun onDatagram(bytes: ByteArray) = post { tap?.onDatagram(bytes) }

  override fun onUniStream(id: Long, channel: Int) = post { tap?.onUniStream(id, channel) }

  override fun onStreamData(id: Long, bytes: ByteArray, fin: Boolean) = post { tap?.onStreamData(id, bytes, fin) }

  override fun onStats(rttMs: Long, cwnd: Long, lostPackets: Long, congestionEvents: Long) = post {
    if (session.state == QuicSession.State.Connected) stats = LinkStats(rttMs, lostPackets, congestionEvents)
    tap?.onStats(rttMs, cwnd, lostPackets, congestionEvents)
  }

  companion object {
    /** The manager as the app runs it: one worker thread for everything, a scheduler for the clock. */
    fun create(
      sendAction: (QuicAction) -> Unit,
      lanHost: () -> String?,
      onLan: () -> Boolean,
      supportedKinds: Set<QuicKind>,
      autoAcceptKinds: Set<QuicKind>,
      consentKinds: Set<QuicKind>,
      log: (String) -> Unit,
    ): QuicManager {
      val worker = Executors.newSingleThreadExecutor { Thread(it, "quic-manager").apply { isDaemon = true } }
      val scheduler = Executors.newSingleThreadScheduledExecutor { Thread(it, "quic-timer").apply { isDaemon = true } }
      val ticker = object : Ticker {
        private var future: ScheduledFuture<*>? = null
        override fun schedule(delayMs: Long, task: Runnable) {
          future = scheduler.schedule(task, delayMs, TimeUnit.MILLISECONDS)
        }
        override fun cancel() {
          future?.cancel(false)
          future = null
        }
      }
      return QuicManager(
        transport = QuicCoreTransport,
        sendAction = sendAction,
        lanHost = lanHost,
        onLan = onLan,
        supportedKinds = supportedKinds,
        autoAcceptKinds = autoAcceptKinds,
        consentKinds = consentKinds,
        log = log,
        post = { worker.execute(it) },
        ticker = ticker,
        now = { System.nanoTime() / 1_000_000 },
        later = { delayMs, task -> scheduler.schedule(task, delayMs, TimeUnit.MILLISECONDS) },
      )
    }
  }
}
