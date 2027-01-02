package expo.modules.selfadb.quic

// The phone's rules for ONE QUIC session (plan stage 1.7), as pure logic: no sockets, no JNI, no clock of its own (time comes in as
// milliseconds). The Rust client does the connecting and the token; this decides what a q.offer is worth, when to give up and what the
// Mac has to be told. The host (`QuicManager`) feeds events in and carries the returned effects out.
//
//   the phone asked:   idle --request--> awaitingOffer --q.offer + a LAN address--> connecting --client: Connected--> connected --> ended
//   the Mac asked:     idle --q.req--> [awaitingUser --userAnswered(yes)-->] awaitingOffer --...as above   (the user only for `consentKinds`)
//
// The control-phase rules (who may send what) are `QuicHandshake`'s (stage 1.3, phone side); this adds the address check, the clocks
// before the session opens, and the mapping of what the Rust client reports. The Swift twin of the Mac's side is `QuicSession.swift`.

class QuicSession(val config: Config = Config()) {
  data class Config(
    /** Kinds this phone asks for. Stage 1.7: only the debug `echo`. */
    val supportedKinds: Set<QuicKind> = emptySet(),
    /**
     * Kinds a request FROM THE MAC is accepted for without asking anybody (a file the user already sent, the debug `echo`). A kind in
     * neither this set nor [consentKinds] is refused `unsupported`.
     */
    val autoAcceptKinds: Set<QuicKind> = emptySet(),
    /** Kinds the phone's user has to agree to first (stage 3.2: the screen). */
    val consentKinds: Set<QuicKind> = emptySet(),
    /** How long the phone waits for the Mac's offer after asking. */
    val offerWaitMs: Long = 10_000,
    /** Backstop for a client that reports neither Connected nor Failed (its own timeouts are 5 s + 6 s). */
    val connectWatchdogMs: Long = 12_000,
    /**
     * A screen share that ends here tells the Mac with a `q.end` and closes this much later: a close at once reaches the Mac first, and it could
     * not tell "stopped on your phone" from a lost connection.
     */
    val endGraceMs: Long = 300,
  )

  sealed class State {
    object Idle : State() {
      override fun toString() = "Idle"
    }
    /** The Mac asked for something the user has to agree to; the question is on the screen. */
    object AwaitingUser : State() {
      override fun toString() = "AwaitingUser"
    }
    object AwaitingOffer : State() {
      override fun toString() = "AwaitingOffer"
    }
    object Connecting : State() {
      override fun toString() = "Connecting"
    }
    object Connected : State() {
      override fun toString() = "Connected"
    }
    data class Ended(val end: End) : State()
  }

  sealed class End {
    object PeerEnded : End() {
      override fun toString() = "PeerEnded"
    }
    data class PeerRejected(val reason: QuicRejectReason) : End()
    object LocalEnded : End() {
      override fun toString() = "LocalEnded"
    }
    /** The user said no to the Mac's request, or did not answer it in time. */
    object UserDeclined : End() {
      override fun toString() = "UserDeclined"
    }
    object UserTimeout : End() {
      override fun toString() = "UserTimeout"
    }
    object OfferTimeout : End() {
      override fun toString() = "OfferTimeout"
    }
    object ConnectTimeout : End() {
      override fun toString() = "ConnectTimeout"
    }
    object NoAddress : End() {
      override fun toString() = "NoAddress"
    }
    data class Failed(val error: QuicError) : End()
    object LinkLost : End() {
      override fun toString() = "LinkLost"
    }

    /** The LAN-direct link went away (Wi-Fi off, the Mac left the LAN): a session needs it, so the session ends. */
    object LinkChanged : End() {
      override fun toString() = "LinkChanged"
    }
  }

  /** What the host must do. */
  sealed class Effect {
    /** Send this `q.*` action to the Mac as a `cmd` (one link, the one that is up). */
    data class SendAction(val action: QuicAction) : Effect()

    /** Start the Rust client toward the Mac's LAN address. [host] lives in memory only: never logged, never stored. */
    data class Connect(val host: String, val port: Int, val fp: String, val tok: String) : Effect()

    /** Close and forget the client handle (idempotent; it also waits for the CONNECTION_CLOSE to leave), [afterMs] from now. */
    data class Close(val code: Int, val afterMs: Long = 0) : Effect()

    /** Ask the user about the Mac's request; the answer comes back through [userAnswered]. */
    data class AskUser(val kind: QuicKind) : Effect()

    /** The question is over, answered or not: take it off the screen. */
    object StopAsking : Effect() {
      override fun toString() = "StopAsking"
    }
  }

  var state: State = State.Idle
    private set

  private var sid = ""

  /** The kind of the session the MAC asked for and we accepted, else null (a session we asked for). */
  var requestedByMac: QuicKind? = null
    private set
  /** The picture the Mac would like, when it asked for one and said so. */
  var requestedVideo: VideoWish? = null
    private set
  private var handshake: QuicHandshake? = null
  private var offerDeadlineMs = 0L
  private var connectDeadlineMs = 0L

  private val active: Boolean
    get() = state == State.AwaitingUser || state == State.AwaitingOffer || hasClient

  /** The Rust client is running: ending the session has to close it. */
  private val hasClient: Boolean
    get() = state == State.Connecting || state == State.Connected

  // ---- asking ----

  /** Why a request of ours cannot be made right now, or null. */
  fun localRequestRefusal(kind: QuicKind, onLan: Boolean): QuicRejectReason? =
    QuicGate.refusal(active, onLan, kindSupported = kind in config.supportedKinds)

  /** The phone asks the Mac for a session. Nothing happens when it cannot be made ([localRequestRefusal]). */
  fun request(kind: QuicKind, sid: String, onLan: Boolean, nowMs: Long): List<Effect> {
    if (localRequestRefusal(kind, onLan) != null) return emptyList()
    this.sid = sid.lowercase()
    requestedByMac = null
    handshake = QuicHandshake(QuicSide.PHONE, iRequested = true, sid = this.sid, nowMs = nowMs)
    offerDeadlineMs = nowMs + config.offerWaitMs
    state = State.AwaitingOffer
    return listOf(Effect.SendAction(QuicAction.Request(this.sid, kind)))
  }

  // ---- control actions from the Mac ----

  /**
   * An action from the Mac. [hostAddress]: the Mac's LAN address while the LAN link is up (null otherwise); [onLan]: the active link is the
   * LAN. A session needs both: without them the offer is of no use.
   */
  fun receive(action: QuicAction, hostAddress: String?, onLan: Boolean, nowMs: Long): List<Effect> {
    val out = tick(nowMs).toMutableList()
    if (action is QuicAction.Request) {
      if (active && action.sid.lowercase() == sid) return out // the same request delivered twice
      // The Mac asks us. Refused with the gate's reason (a kind we do not accept is `unsupported`, so the Mac never waits for nothing);
      // otherwise accepted, at once or when the user agrees, and the offer that follows is handled like one for a session we asked for.
      val needsUser = action.kind in config.consentKinds
      val refusal = QuicGate.refusal(active, onLan, kindSupported = needsUser || action.kind in config.autoAcceptKinds)
      if (refusal != null) return out + Effect.SendAction(QuicAction.Reject(action.sid, refusal))
      sid = action.sid.lowercase()
      val asked = QuicHandshake(QuicSide.PHONE, iRequested = false, sid = sid, nowMs = nowMs)
      handshake = asked
      requestedByMac = action.kind
      requestedVideo = action.video
      if (needsUser) {
        state = State.AwaitingUser
        return out + Effect.AskUser(action.kind)
      }
      asked.send(QuicAction.Accept(sid), nowMs)
      offerDeadlineMs = nowMs + config.offerWaitMs
      state = State.AwaitingOffer
      return out + Effect.SendAction(QuicAction.Accept(sid))
    }
    val hs = handshake
    if (!active || hs == null) return out
    val verdict = hs.receive(action, nowMs)
    if (verdict !is QuicHandshake.Verdict.Applied) return out
    return when (val phase = verdict.phase) {
      is QuicHandshake.Phase.Offered -> {
        val offer = phase.offer
        if (hostAddress == null || !onLan) {
          out + finish(End.NoAddress, tellMac = true, close = false)
        } else {
          state = State.Connecting
          connectDeadlineMs = nowMs + config.connectWatchdogMs
          out + Effect.Connect(hostAddress, offer.port, offer.fp, offer.tok)
        }
      }
      is QuicHandshake.Phase.Closed -> when (val reason = phase.reason) {
        is QuicHandshake.Close.Ended -> out + finish(End.PeerEnded, tellMac = false, close = hasClient)
        is QuicHandshake.Close.Rejected -> out + finish(End.PeerRejected(reason.reason), tellMac = false, close = false)
        is QuicHandshake.Close.TimedOut -> out + finish(End.OfferTimeout, tellMac = true, close = false)
      }
      else -> out
    }
  }

  /**
   * The user's answer to the Mac's request. Null: nobody is waiting for it any more (the Mac gave up, the time was over, the link went
   * away), so whatever a yes has already started must be undone.
   */
  fun userAnswered(yes: Boolean, nowMs: Long): List<Effect>? {
    val late = tick(nowMs)
    val hs = handshake
    if (state != State.AwaitingUser || hs == null) return late.ifEmpty { null }
    if (!yes) {
      hs.send(QuicAction.Reject(sid, QuicRejectReason.DENIED), nowMs)
      return finish(End.UserDeclined, tellMac = false, close = false, refusing = QuicRejectReason.DENIED)
    }
    hs.send(QuicAction.Accept(sid), nowMs)
    offerDeadlineMs = nowMs + config.offerWaitMs
    state = State.AwaitingOffer
    return listOf(Effect.SendAction(QuicAction.Accept(sid)), Effect.StopAsking)
  }

  // ---- what the Rust client reports ----

  /** The client got `OK`: the session is open. */
  fun connected(nowMs: Long): List<Effect> {
    if (state != State.Connecting) return emptyList()
    state = State.Connected
    return emptyList()
  }

  /** The client could not open the session (any [QuicError]); the Mac is told and the handle released. */
  fun failed(error: QuicError, nowMs: Long): List<Effect> {
    if (state != State.Connecting) return emptyList()
    return finish(End.Failed(error), tellMac = true, close = true)
  }

  /** The Mac said `END` on the session stream. */
  fun peerEnded(nowMs: Long): List<Effect> {
    if (state != State.Connected && state != State.Connecting) return emptyList()
    return finish(End.PeerEnded, tellMac = false, close = true)
  }

  /** The client is done: [code] 0 = clean (by us or the peer), otherwise a [QuicError] number. Only a lost connection ends a session here. */
  fun closed(code: Int, nowMs: Long): List<Effect> {
    if (state != State.Connected && state != State.Connecting) return emptyList()
    return when (code) {
      QuicError.LinkLost.code -> finish(End.LinkLost, tellMac = false, close = true)
      // Not told with a `q.end`: the Mac would say that the phone's user stopped it. The closed connection says that something went wrong.
      QuicError.NoCredit.code -> finish(End.Failed(QuicError.NoCredit), tellMac = false, close = true)
      else -> emptyList()
    }
  }

  /** The phone ends the session (the user, Unpair, the link going away). The Mac is told first. */
  fun end(nowMs: Long): List<Effect> {
    if (!active) return emptyList()
    return finish(End.LocalEnded, tellMac = true, close = hasClient)
  }

  /**
   * The LAN-direct link is gone. The Mac is still told, best effort, over whatever link is left (`sendCmd` falls back to the relay when
   * the LAN is down, and queues for a short while when nothing is up); the client is closed.
   */
  fun linkLost(nowMs: Long): List<Effect> {
    if (!active) return emptyList()
    return finish(End.LinkChanged, tellMac = true, close = hasClient)
  }

  // ---- the clock ----

  /** When the host should call [tick] next (null: nothing waits on a clock). */
  val nextDeadlineMs: Long?
    get() = when (state) {
      State.AwaitingUser -> userDeadlineMs
      State.AwaitingOffer -> offerDeadlineMs
      State.Connecting -> connectDeadlineMs
      else -> null
    }

  /** Applies every limit that has passed (`now >= deadline`); each one is reported once. */
  fun tick(nowMs: Long): List<Effect> = when {
    state == State.AwaitingUser && nowMs >= (userDeadlineMs ?: 0L) ->
      finish(End.UserTimeout, tellMac = false, close = false, refusing = QuicRejectReason.TIMEOUT)
    state == State.AwaitingOffer && nowMs >= offerDeadlineMs -> finish(End.OfferTimeout, tellMac = true, close = false)
    state == State.Connecting && nowMs >= connectDeadlineMs -> finish(End.ConnectTimeout, tellMac = true, close = true)
    else -> emptyList()
  }

  private val userDeadlineMs: Long?
    get() = (handshake?.phase as? QuicHandshake.Phase.AwaitingUser)?.deadlineMs

  /** [refusing]: the Mac's request was never served, so it gets a `q.reject` with this reason instead of a `q.end`. */
  private fun finish(end: End, tellMac: Boolean, close: Boolean, refusing: QuicRejectReason? = null): List<Effect> {
    val out = mutableListOf<Effect>()
    if (refusing != null) out += Effect.SendAction(QuicAction.Reject(sid, refusing)) else if (tellMac) out += Effect.SendAction(QuicAction.End(sid))
    if (close) out += Effect.Close(0, afterMs = if (end == End.LocalEnded && requestedByMac == QuicKind.CAST) config.endGraceMs else 0)
    if (state == State.AwaitingUser) out += Effect.StopAsking
    state = State.Ended(end)
    return out
  }
}
