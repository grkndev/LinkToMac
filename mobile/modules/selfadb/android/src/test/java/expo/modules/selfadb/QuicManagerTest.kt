package expo.modules.selfadb

import expo.modules.selfadb.quic.ConnectRefusal
import expo.modules.selfadb.quic.ConnectResult
import expo.modules.selfadb.quic.EncoderConfig
import expo.modules.selfadb.quic.FrameSink
import expo.modules.selfadb.quic.QuicAction
import expo.modules.selfadb.quic.QuicChannel
import expo.modules.selfadb.quic.QuicError
import expo.modules.selfadb.quic.QuicEvents
import expo.modules.selfadb.quic.QuicKind
import expo.modules.selfadb.quic.QuicManager
import expo.modules.selfadb.quic.QuicOffer
import expo.modules.selfadb.quic.QuicRejectReason
import expo.modules.selfadb.quic.QuicFileOutEvents
import expo.modules.selfadb.quic.QuicFileStream
import expo.modules.selfadb.quic.QuicSession
import expo.modules.selfadb.quic.SendStart
import expo.modules.selfadb.quic.QuicTransport
import expo.modules.selfadb.quic.VideoCodec
import expo.modules.selfadb.quic.VideoSender
import expo.modules.selfadb.quic.VideoWish
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The host of the phone's QUIC session (stage 1.7): it carries out what the pure rules ([QuicSession]) decide, over a fake transport,
 * a manual clock and a manual timer, so no JNI, no thread and no wall clock is involved. The most important check is the last group:
 * nothing it logs may contain an address, a port, a fingerprint, a token or a session id.
 */
class QuicManagerTest {
  private val host = "192.168.1.10"
  private val fp = "ab".repeat(32)
  private val tok = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
  private val port = 53125

  private class FakeTransport : QuicTransport {
    val calls = mutableListOf<String>()
    var connectArgs: List<Any>? = null
    var result: ConnectResult = ConnectResult.Started(7)
    var events: QuicEvents? = null
    override fun connect(host: String, port: Int, fpHex: String, tokB64: String, events: QuicEvents): ConnectResult {
      calls += "connect"
      connectArgs = listOf(host, port, fpHex, tokB64)
      this.events = events
      return result
    }
    override fun sessionWrite(handle: Long, line: String): Boolean { calls += "write:$handle:$line"; return true }
    override fun sendDatagram(handle: Long, bytes: ByteArray): Boolean { calls += "datagram:$handle:${bytes.size}"; return true }
    override fun openUni(handle: Long, channel: QuicChannel): Long? { calls += "openUni:$handle:${channel.typeId}"; return 11L }
    override fun streamWrite(handle: Long, id: Long, bytes: ByteArray): Boolean { calls += "streamWrite:$handle:$id"; return true }
    override fun streamFinish(handle: Long, id: Long): Boolean { calls += "streamFinish:$handle:$id"; return true }
    override fun sendFrame(handle: Long, channel: QuicChannel, data: java.nio.ByteBuffer, ptsUs: Long, config: EncoderConfig?): Boolean {
      calls += "sendFrame:$handle:${channel.typeId}:${data.remaining()}:$ptsUs:${config?.let { "${it.codec.wire} ${it.width}x${it.height}" } ?: "-"}"
      return true
    }
    override fun limitVideo(handle: Long, wish: VideoWish): Boolean { calls += "limit:$handle:${wish.maxRes}:${wish.fps}:${wish.kbps}:${wish.adapt}"; return true }
    var fileDecideResult = true
    override fun fileDecide(handle: Long, key: Long, have: Long, fd: Int, err: Int): Boolean { calls += "fileDecide:$handle:$key:$have:$fd:$err"; return fileDecideResult }
    override fun fileFinish(handle: Long, key: Long, err: Int): Boolean { calls += "fileFinish:$handle:$key:$err"; return true }
    override fun sendTestFile(handle: Long, size: Long, id: String, name: String): Boolean { calls += "sendTestFile:$handle:$size:$id:$name"; return true }
    var sendFileResult = SendStart.STARTED
    override fun sendFile(handle: Long, key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long, fd: Int): SendStart {
      calls += "sendFile:$handle:$key:$id:$name:${dir ?: "-"}:$mime:$size:$mtime:$fd"
      return sendFileResult
    }
    override fun cancelFile(handle: Long, key: Long): Boolean { calls += "cancelFile:$handle:$key"; return true }
    override fun cancelReceive(handle: Long, key: Long): Boolean { calls += "cancelReceive:$handle:$key"; return true }
    override fun close(handle: Long, code: Int) { calls += "close:$handle:$code" }
  }

  private class ManualTicker : QuicManager.Ticker {
    var scheduledDelay: Long? = null
    var task: Runnable? = null
    override fun schedule(delayMs: Long, task: Runnable) { scheduledDelay = delayMs; this.task = task }
    override fun cancel() { scheduledDelay = null; task = null }
  }

  private class Rig(
    val transport: FakeTransport = FakeTransport(), kinds: Set<QuicKind> = setOf(QuicKind.ECHO, QuicKind.FILE), consent: Set<QuicKind> = emptySet(),
  ) {
    var clock = 1_000L
    var lanHost: String? = "192.168.1.10"
    var onLan = true
    val sent = mutableListOf<QuicAction>()
    val logs = mutableListOf<String>()
    val ticker = ManualTicker()
    val accepted = mutableListOf<QuicKind>()
    val manager = QuicManager(
      transport = transport,
      sendAction = { sent += it },
      lanHost = { lanHost },
      onLan = { onLan },
      supportedKinds = kinds,
      autoAcceptKinds = kinds,
      consentKinds = consent,
      log = { logs += it },
      post = { it.run() },
      ticker = ticker,
      now = { clock },
    ).also { it.onMacRequestAccepted = { kind -> accepted += kind } }
  }

  private fun requestedSid(rig: Rig): String = (rig.sent.first() as QuicAction.Request).sid

  private fun offerFor(sid: String, p: Int = port) = QuicAction.Offer(QuicOffer(sid, p, fp, tok))

  private fun connecting(rig: Rig = Rig()): Rig {
    rig.manager.requestEcho()
    rig.manager.handle(offerFor(requestedSid(rig)))
    return rig
  }

  private fun connected(rig: Rig = connecting()): Rig {
    rig.transport.events!!.onConnected()
    return rig
  }

  // ---- the happy path ----

  @Test fun requestingEchoSendsAQuicRequestAndWaits() {
    val rig = Rig()
    rig.manager.requestEcho()
    val request = rig.sent.single() as QuicAction.Request
    assertEquals(QuicKind.ECHO, request.kind)
    assertEquals(QuicSession.State.AwaitingOffer, rig.manager.state)
  }

  @Test fun anOfferMakesTheClientConnectToTheLanAddressWithTheOfferedValues() {
    val rig = connecting()
    assertEquals(listOf<Any>(host, port, fp, tok), rig.transport.connectArgs)
    assertEquals(QuicSession.State.Connecting, rig.manager.state)
  }

  @Test fun theClientReportingConnectedOpensTheSession() {
    val rig = connected()
    assertEquals(QuicSession.State.Connected, rig.manager.state)
  }

  @Test fun sessionLinesDatagramsAndStreamsGoToTheCurrentHandle() {
    val rig = connected()
    assertTrue(rig.manager.sendSessionLine("hello"))
    assertTrue(rig.manager.sendDatagram(byteArrayOf(1, 2, 3)))
    val id = rig.manager.openUni(QuicChannel.SCREEN)
    assertEquals(11L, id)
    assertTrue(rig.manager.streamWrite(11, byteArrayOf(1)))
    assertTrue(rig.manager.streamFinish(11))
    assertEquals(listOf("connect", "write:7:hello", "datagram:7:3", "openUni:7:2", "streamWrite:7:11", "streamFinish:7:11"), rig.transport.calls)
  }

  @Test fun withNoSessionThereIsNothingToSendOn() {
    val rig = Rig()
    assertFalse(rig.manager.sendSessionLine("x"))
    assertFalse(rig.manager.sendDatagram(byteArrayOf(1)))
    assertEquals(null, rig.manager.openUni(QuicChannel.FILE))
    assertTrue(rig.transport.calls.isEmpty())
  }

  // ---- files the Mac pushes (stage 2.3) ----

  private class RecordingFiles : expo.modules.selfadb.quic.QuicFileEvents {
    val seen = mutableListOf<String>()
    override fun onFileOffer(key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long) { seen += "offer:$key:$id:$name:$dir:$mime:$size:$mtime" }
    override fun onFileWritten(key: Long) { seen += "written:$key" }
    override fun onFileFailed(key: Long, code: Int) { seen += "failed:$key:$code" }
  }

  @Test fun fileEventsReachTheFilesTargetAndAreDroppedWithoutOne() {
    val rig = connected()
    rig.manager.onFileOffer(1, "0a1b2c3d", "a.bin", null, "x/y", 5, 6) // nobody listens yet: nothing happens, nothing throws
    val files = RecordingFiles()
    rig.manager.files = files
    rig.manager.onFileOffer(2, "0a1b2c3d", "a.bin", "Dir", "x/y", 5, 6)
    rig.manager.onFileWritten(2)
    rig.manager.onFileFailed(3, 4)
    assertEquals(listOf("offer:2:0a1b2c3d:a.bin:Dir:x/y:5:6", "written:2", "failed:3:4"), files.seen)
  }

  @Test fun anAnswerReachesTheCoreOfTheCurrentSessionAndSaysWhetherItWasInTime() {
    val rig = connected()
    assertEquals(expo.modules.selfadb.quic.FileAnswer.DELIVERED, rig.manager.decide(5, 1_048_576, 33, 0))
    rig.transport.fileDecideResult = false
    assertEquals(expo.modules.selfadb.quic.FileAnswer.LATE, rig.manager.decide(6, 0, -1, 2))
    assertTrue(rig.manager.finish(5, 0))
    assertEquals(
      listOf("connect", "fileDecide:7:5:1048576:33:0", "fileDecide:7:6:0:-1:2", "fileFinish:7:5:0"),
      rig.transport.calls,
    )
  }

  @Test fun withoutASessionAnAnswerNeverReachesTheCoreSoTheCallerKeepsItsDescriptor() {
    val rig = Rig()
    assertEquals(expo.modules.selfadb.quic.FileAnswer.NO_LINK, rig.manager.decide(5, 0, 33, 0))
    assertFalse(rig.manager.finish(5, 0))
    assertTrue(rig.transport.calls.isEmpty())
  }

  // ---- the debug test sender (stage 2.4) ----

  @Test fun theDebugTestSenderNeedsAnOpenSessionAndNamesTheFileAfterItsId() {
    val none = Rig()
    assertFalse(none.manager.debugSendTestFile(1_000, "0a1b2c3d"))
    assertTrue(none.transport.calls.isEmpty())

    val rig = connected()
    assertTrue(rig.manager.debugSendTestFile(3_145_728, "0a1b2c3d"))
    assertEquals(listOf("connect", "sendTestFile:7:3145728:0a1b2c3d:push-0a1b2c3d.bin"), rig.transport.calls)
  }

  @Test fun theVerdictOfTheDebugTestSenderIsLoggedAsFixedWordsAndNumbers() {
    val rig = connected()
    rig.logs.clear()
    rig.manager.onTestFileSent(true, 3_145_728, 900, 0)
    rig.manager.onTestFileSent(false, 0, 12, expo.modules.selfadb.quic.QuicFileStream.WireError.SPACE.number)
    rig.manager.onTestFileSent(false, 0, 12, expo.modules.selfadb.quic.QuicFileStream.WireError.BAD_ID.number)
    rig.manager.onTestFileSent(false, 0, 12, 0)    // the stream broke: no code
    rig.manager.onTestFileSent(false, 0, 12, 99)   // a number nobody knows reads as a broken stream, never as text
    assertEquals(
      listOf(
        "quic-file-push: SENT ok have=3145728 ms=900",
        "quic-file-push: SENT err space",
        "quic-file-push: SENT err bad-id",
        "quic-file-push: SENT err broken",
        "quic-file-push: SENT err broken",
      ),
      rig.logs,
    )
  }

  // ---- the refusals ----

  @Test fun withoutALanAddressNoClientIsStartedAndTheMacIsTold() {
    val rig = Rig().also { it.lanHost = null }
    rig.manager.requestEcho()
    rig.manager.handle(offerFor(requestedSid(rig)))
    assertFalse("connect" in rig.transport.calls)
    assertEquals(QuicAction.End(requestedSid(rig)), rig.sent.last())
    assertEquals(QuicSession.State.Ended(QuicSession.End.NoAddress), rig.manager.state)
  }

  @Test fun aTransportThatCannotStartEndsTheSessionAsInternal() {
    val rig = Rig(FakeTransport().also { it.result = ConnectResult.Refused(ConnectRefusal.Unavailable) })
    rig.manager.requestEcho()
    rig.manager.handle(offerFor(requestedSid(rig)))
    assertEquals(QuicSession.State.Ended(QuicSession.End.Failed(QuicError.Internal)), rig.manager.state)
    assertEquals(QuicAction.End(requestedSid(rig)), rig.sent.last())
  }

  @Test fun theMacRefusingEndsTheRequest() {
    val rig = Rig()
    rig.manager.requestEcho()
    rig.manager.handle(QuicAction.Reject(requestedSid(rig), QuicRejectReason.UNSUPPORTED))
    assertEquals(QuicSession.State.Ended(QuicSession.End.PeerRejected(QuicRejectReason.UNSUPPORTED)), rig.manager.state)
  }

  @Test fun aRequestFromTheMacIsAnsweredUnsupported() {
    val rig = Rig()
    val other = "223e4567-e89b-12d3-a456-426614174000"
    rig.manager.handle(QuicAction.Request(other, QuicKind.CAST))
    assertEquals(listOf<QuicAction>(QuicAction.Reject(other, QuicRejectReason.UNSUPPORTED)), rig.sent)
  }

  @Test fun aFileRequestFromTheMacIsAcceptedWithoutAsking() {
    val rig = Rig()
    val sid = "223e4567-e89b-12d3-a456-426614174000"
    rig.manager.handle(QuicAction.Request(sid, QuicKind.FILE))
    assertEquals(listOf<QuicAction>(QuicAction.Accept(sid)), rig.sent)
    assertEquals(listOf(QuicKind.FILE), rig.accepted)
  }

  // ---- what the client reports ----

  @Test fun everyFailureTellsTheMacAndReleasesTheHandle() {
    for (error in QuicError.entries) {
      val rig = connecting()
      rig.transport.events!!.onFailed(error.code)
      assertEquals("$error", QuicSession.State.Ended(QuicSession.End.Failed(error)), rig.manager.state)
      assertEquals("$error", QuicAction.End(requestedSid(rig)), rig.sent.last())
      assertEquals("$error", "close:7:0", rig.transport.calls.last())
    }
  }

  @Test fun anUnknownFailureCodeIsInternal() {
    val rig = connecting()
    rig.transport.events!!.onFailed(99)
    assertEquals(QuicSession.State.Ended(QuicSession.End.Failed(QuicError.Internal)), rig.manager.state)
  }

  @Test fun theMacEndingTheSessionReleasesTheHandleWithoutAnotherEnd() {
    val rig = connected()
    val before = rig.sent.size
    rig.transport.events!!.onPeerEnded()
    assertEquals(QuicSession.State.Ended(QuicSession.End.PeerEnded), rig.manager.state)
    assertEquals(before, rig.sent.size)
    assertEquals("close:7:0", rig.transport.calls.last())
  }

  // ---- the screen's frames (stage 3.4) ----

  private val portrait = EncoderConfig(VideoCodec.H264, 1080, 2340, 60, 12_000_000)

  @Test fun framesGoOutOnlyWhileASessionIsOpenAndOnlyAKeyFrameSaysItsSize() {
    val rig = Rig()
    val seen = mutableListOf<String>()
    val meter = object : FrameSink {
      override fun onConfig(config: EncoderConfig) { seen += "config" }
      override fun onFrame(data: java.nio.ByteBuffer, ptsUs: Long, key: Boolean) { seen += "$ptsUs" }
    }
    val sender = VideoSender({ data, ptsUs, config -> rig.manager.sendFrame(data, ptsUs, config) }, also = meter)
    val frame = java.nio.ByteBuffer.allocateDirect(10).apply { position(2); limit(7) }
    sender.onConfig(portrait)
    sender.onFrame(frame, 1, true)
    assertTrue(rig.transport.calls.none { it.startsWith("sendFrame") })
    connected(connecting(rig))
    sender.onFrame(frame, 2, true)
    sender.onFrame(frame, 3, false)
    sender.onConfig(portrait.copy(width = 2340, height = 1080))
    sender.onFrame(frame, 4, true)
    assertEquals(
      listOf("sendFrame:7:2:5:2:h264 1080x2340", "sendFrame:7:2:5:3:-", "sendFrame:7:2:5:4:h264 2340x1080"),
      rig.transport.calls.filter { it.startsWith("sendFrame") },
    )
    assertEquals(listOf("config", "1", "2", "3", "config", "4"), seen)
  }

  @Test fun aWantedKeyFrameReachesTheEncoderAndFramesLeftOutAreLoggedOnce() {
    val rig = connected()
    var wanted = 0
    rig.manager.onKeyFrameWanted = { wanted++ }
    val events = rig.transport.events!!
    events.onKeyFrameWanted(0) // the Mac just asks
    assertTrue(rig.logs.none { it.startsWith("video:") })
    events.onKeyFrameWanted(12)
    events.onKeyFrameWanted(12) // asked again: nothing new was left out
    events.onKeyFrameWanted(20)
    assertEquals(4, wanted)
    assertEquals(listOf("video: the link fell behind, 12 frames left out", "video: the link fell behind, 8 frames left out"), rig.logs.filter { it.startsWith("video:") })
  }

  /** The Mac asked for the screen, the user agreed, the session is open. */
  private fun casting(wish: VideoWish?): Rig {
    val rig = Rig(consent = setOf(QuicKind.CAST))
    val sid = "223e4567-e89b-12d3-a456-426614174000"
    rig.manager.handle(QuicAction.Request(sid, QuicKind.CAST, wish))
    rig.manager.userAnswered(true)
    rig.manager.handle(offerFor(sid))
    rig.transport.events!!.onConnected()
    return rig
  }

  @Test fun thePictureFollowsTheMacsWishAndWhatTheLinkCarries() {
    val rig = casting(VideoWish(codecs = listOf(VideoCodec.HEVC), fps = 30, maxKbps = 4000))
    val told = mutableListOf<VideoWish>()
    rig.manager.onEncodeAs = { told += it }
    assertEquals(listOf("limit:7:1080:30:4000:true"), rig.transport.calls.filter { it.startsWith("limit") })
    rig.transport.events!!.onEncodeAs(1500, 30, 720)
    assertEquals(VideoWish(codecs = listOf(VideoCodec.HEVC), fps = 30, maxRes = 720, maxKbps = 1500), told.single())
    rig.transport.events!!.onSessionLine(VideoWish(maxRes = 720, adapt = false).line())
    rig.transport.events!!.onSessionLine("SOMETHING NEW")
    assertEquals(listOf("limit:7:1080:30:4000:true", "limit:7:720:60:5333:false"), rig.transport.calls.filter { it.startsWith("limit") })
  }

  @Test fun aWishInAnotherKindOfSessionIsNoWish() {
    val rig = connected()
    rig.transport.events!!.onSessionLine(VideoWish().line())
    assertTrue(rig.transport.calls.none { it.startsWith("limit") })
  }

  @Test fun aMacThatTakesNoMoreFramesEndsTheSession() {
    val rig = connected()
    rig.transport.events!!.onClosed(QuicError.NoCredit.code)
    assertEquals(QuicSession.State.Ended(QuicSession.End.Failed(QuicError.NoCredit)), rig.manager.state)
    assertTrue(rig.logs.contains("quic: the Mac takes no more frames"))
    assertTrue("a `q.end` would read as: stopped on your phone", rig.sent.none { it is QuicAction.End })
    assertEquals("close:7:0", rig.transport.calls.last())
  }

  @Test fun aLostConnectionEndsTheSession() {
    val rig = connected()
    rig.transport.events!!.onClosed(QuicError.LinkLost.code)
    assertEquals(QuicSession.State.Ended(QuicSession.End.LinkLost), rig.manager.state)
  }

  @Test fun endingLocallyTellsTheMacAndClosesTheClient() {
    val rig = connected()
    rig.manager.end()
    assertEquals(QuicSession.State.Ended(QuicSession.End.LocalEnded), rig.manager.state)
    assertEquals(QuicAction.End(requestedSid(rig)), rig.sent.last())
    assertEquals("close:7:0", rig.transport.calls.last())
  }

  @Test fun nothingCanBeSentOnceTheSessionIsClosed() {
    val rig = connected()
    rig.manager.end()
    assertFalse(rig.manager.sendSessionLine("late"))
    assertFalse(rig.manager.sendDatagram(byteArrayOf(1)))
    assertEquals(null, rig.manager.openUni(QuicChannel.SCREEN))
    assertFalse(rig.transport.calls.any { it.startsWith("write") || it.startsWith("datagram") || it.startsWith("openUni") })
  }

  @Test fun closingTwiceDoesNotTouchAHandleThatIsGone() {
    val rig = connected()
    rig.manager.end()
    val closes = rig.transport.calls.count { it.startsWith("close") }
    rig.manager.end()
    assertEquals(closes, rig.transport.calls.count { it.startsWith("close") })
  }

  // ---- the link goes away (stage 1.8) ----

  @Test fun theLanLinkGoingAwayEndsTheSessionTellsTheMacAndClosesTheClient() {
    val rig = connected()
    rig.manager.linkLost()
    assertEquals(QuicSession.State.Ended(QuicSession.End.LinkChanged), rig.manager.state)
    assertEquals(QuicAction.End(requestedSid(rig)), rig.sent.last())
    assertEquals("close:7:0", rig.transport.calls.last())
    assertFalse(rig.manager.sendSessionLine("late"))
  }

  @Test fun theLinkGoingAwayWhileWaitingForAnOfferEndsTheRequest() {
    val rig = Rig()
    rig.manager.requestEcho()
    rig.manager.linkLost()
    assertEquals(QuicSession.State.Ended(QuicSession.End.LinkChanged), rig.manager.state)
    assertEquals(QuicAction.End(requestedSid(rig)), rig.sent.last())
    assertEquals(null, rig.ticker.scheduledDelay)
  }

  @Test fun theLinkGoingAwayWithNoSessionDoesNothing() {
    val rig = Rig()
    rig.manager.linkLost()
    assertTrue(rig.sent.isEmpty() && rig.transport.calls.isEmpty())
  }

  // ---- the Mac asks, the phone accepts (stage 1.8) ----

  @Test fun aMacRequestForTheEchoKindIsAcceptedAndTheHostIsToldWhichKind() {
    val rig = Rig()
    val other = "223e4567-e89b-12d3-a456-426614174000"
    rig.manager.handle(QuicAction.Request(other, QuicKind.ECHO))
    assertEquals(listOf<QuicAction>(QuicAction.Accept(other)), rig.sent)
    assertEquals(listOf(QuicKind.ECHO), rig.accepted)
    assertEquals(QuicSession.State.AwaitingOffer, rig.manager.state)
    rig.manager.handle(offerFor(other))
    assertEquals(listOf<Any>(host, port, fp, tok), rig.transport.connectArgs)
  }

  @Test fun aMacRequestThatIsRefusedTellsNobodyAboutAnAcceptance() {
    val rig = Rig()
    rig.manager.handle(QuicAction.Request("223e4567-e89b-12d3-a456-426614174000", QuicKind.CAST))
    assertTrue(rig.accepted.isEmpty())
  }

  // ---- saying what happened, plainly (stage 1.8) ----

  @Test fun askingOffTheLanSaysItNeedsTheSameWifiAndAsksNobody() {
    val rig = Rig().also { it.onLan = false }
    rig.manager.requestEcho()
    assertTrue(rig.sent.isEmpty())
    assertTrue(rig.manager.lastOutcome, rig.manager.lastOutcome!!.contains("same Wi-Fi"))
  }

  @Test fun aForcedRequestIsSentEvenOffTheLanSoTheOtherSideCanRefuseIt() {
    val rig = Rig().also { it.onLan = false }
    rig.manager.requestEcho(force = true)
    assertTrue(rig.sent.single() is QuicAction.Request)
  }

  @Test fun theMacRefusingBecauseOfTheLinkSaysItNeedsTheSameWifi() {
    val rig = Rig()
    rig.manager.requestEcho()
    rig.manager.handle(QuicAction.Reject(requestedSid(rig), QuicRejectReason.RELAY))
    assertTrue(rig.manager.lastOutcome, rig.manager.lastOutcome!!.contains("same Wi-Fi"))
  }

  @Test fun theOtherOutcomesHavePlainSentences() {
    fun outcome(drive: (Rig) -> Unit): String { val rig = Rig(); drive(rig); return rig.manager.lastOutcome ?: "" }
    assertTrue(outcome { it.manager.requestEcho(); it.manager.handle(QuicAction.Reject(requestedSid(it), QuicRejectReason.UNSUPPORTED)) }.contains("does not offer"))
    assertTrue(outcome { it.manager.requestEcho(); it.manager.handle(QuicAction.Reject(requestedSid(it), QuicRejectReason.BUSY)) }.contains("busy"))
    assertTrue(outcome { connected(connecting(it)) }.contains("connected"))
    assertTrue(outcome { val r = connecting(it); r.transport.events!!.onFailed(QuicError.TokenRejected.code) }.contains("TokenRejected"))
    assertTrue(outcome { val r = connected(connecting(it)); r.manager.linkLost() }.contains("LAN link went away"))
    assertTrue(outcome { val r = connected(connecting(it)); r.transport.events!!.onPeerEnded() }.contains("ended by the Mac"))
    assertTrue(outcome { it.lanHost = null; it.manager.requestEcho(); it.manager.handle(offerFor(requestedSid(it))) }.contains("address"))
  }

  @Test fun anOfferThatNeverComesIsReportedAsNoAnswerFromAPossiblyOlderMac() {
    val rig = Rig()
    rig.manager.requestEcho()
    rig.clock += 10_000
    rig.ticker.task!!.run()
    assertTrue(rig.manager.lastOutcome, rig.manager.lastOutcome!!.contains("never answered"))
  }

  @Test fun theEndOfASessionIsReportedOnceAndOnlyWhenItEnds() {
    val rig = Rig()
    val seen = mutableListOf<QuicSession.End>()
    rig.manager.onEnded = { seen += it }
    rig.manager.requestEcho()
    assertTrue(seen.isEmpty())
    rig.manager.handle(QuicAction.Reject(requestedSid(rig), QuicRejectReason.RELAY))
    assertEquals(listOf<QuicSession.End>(QuicSession.End.PeerRejected(QuicRejectReason.RELAY)), seen)
    rig.manager.end()   // nothing is running any more
    assertEquals(1, seen.size)
  }

  @Test fun nothingTheUserMaySeeNamesTheAddressThePortTheFingerprintTheTokenOrTheSession() {
    val rig = Rig()
    rig.manager.requestEcho()
    val sid = requestedSid(rig)
    rig.manager.handle(offerFor(sid))
    val outcomes = mutableListOf<String?>(rig.manager.lastOutcome)
    rig.transport.events!!.onConnected()
    outcomes += rig.manager.lastOutcome
    rig.transport.events!!.onFailed(QuicError.FpMismatch.code)
    outcomes += rig.manager.lastOutcome
    val everything = outcomes.joinToString("\n")
    for (secret in listOf(host, port.toString(), fp, tok, sid)) assertFalse("an outcome contains $secret", everything.contains(secret))
  }

  // ---- link statistics for the diagnostics report (stage 1.9) ----

  @Test fun theLatestStatisticsAreKeptWhileTheSessionIsOpen() {
    val rig = connected()
    assertEquals(null, rig.manager.stats)
    rig.transport.events!!.onStats(5, 12_000, 2, 1)
    assertEquals(QuicManager.LinkStats(rttMs = 5, lostPackets = 2, congestionEvents = 1), rig.manager.stats)
    rig.transport.events!!.onStats(7, 12_500, 3, 1)
    assertEquals(QuicManager.LinkStats(rttMs = 7, lostPackets = 3, congestionEvents = 1), rig.manager.stats)
  }

  @Test fun statisticsAreForgottenWhenTheSessionEndsHoweverItEnds() {
    val enders: List<(Rig) -> Unit> = listOf(
      { it.manager.end() },
      { it.manager.linkLost() },
      { it.transport.events!!.onPeerEnded() },
      { it.transport.events!!.onClosed(QuicError.LinkLost.code) },
    )
    for ((i, end) in enders.withIndex()) {
      val rig = connected()
      rig.transport.events!!.onStats(5, 12_000, 2, 1)
      end(rig)
      assertEquals("ender $i", null, rig.manager.stats)
    }
  }

  @Test fun aLateStatisticsEventAfterTheEndIsIgnored() {
    val rig = connected()
    val events = rig.transport.events!!
    rig.manager.end()
    events.onStats(9, 9, 9, 9)
    assertEquals(null, rig.manager.stats)
  }

  @Test fun statisticsBeforeTheSessionOpenedAreNotKept() {
    val rig = connecting()
    rig.transport.events!!.onStats(1, 1, 1, 1)
    assertEquals(null, rig.manager.stats)
  }

  @Test fun statisticsStillReachTheTap() {
    val rig = connected()
    var seen = -1L
    rig.manager.tap = object : QuicEvents by NoopEvents { override fun onStats(rttMs: Long, cwnd: Long, lostPackets: Long, congestionEvents: Long) { seen = rttMs } }
    rig.transport.events!!.onStats(4, 1, 1, 1)
    assertEquals(4L, seen)
  }

  private object NoopEvents : QuicEvents {
    override fun onConnected() = Unit
    override fun onFailed(code: Int) = Unit
    override fun onSessionLine(line: String) = Unit
    override fun onPeerEnded() = Unit
    override fun onDatagram(bytes: ByteArray) = Unit
    override fun onUniStream(id: Long, channel: Int) = Unit
    override fun onStreamData(id: Long, bytes: ByteArray, fin: Boolean) = Unit
    override fun onStats(rttMs: Long, cwnd: Long, lostPackets: Long, congestionEvents: Long) = Unit
    override fun onClosed(code: Int) = Unit
  }

  // ---- the clock ----

  @Test fun theHostAsksTheTimerForTheNextDeadlineAndTicksTheRules() {
    val rig = Rig()
    rig.manager.requestEcho()
    assertEquals(10_000L, rig.ticker.scheduledDelay)
    rig.clock += 10_000
    rig.ticker.task!!.run()
    assertEquals(QuicSession.State.Ended(QuicSession.End.OfferTimeout), rig.manager.state)
    assertEquals(QuicAction.End(requestedSid(rig)), rig.sent.last())
    assertEquals(null, rig.ticker.scheduledDelay)
  }

  @Test fun anOpenSessionNeedsNoTimer() {
    val rig = connected()
    assertEquals(null, rig.ticker.scheduledDelay)
  }

  // ---- tapping the events (the debug self-test uses it) ----

  @Test fun everyClientEventIsForwardedToTheTap() {
    val rig = connected()
    val seen = mutableListOf<String>()
    rig.manager.tap = object : QuicEvents {
      override fun onConnected() { seen += "connected" }
      override fun onFailed(code: Int) { seen += "failed" }
      override fun onSessionLine(line: String) { seen += "line:$line" }
      override fun onPeerEnded() { seen += "peerEnded" }
      override fun onDatagram(bytes: ByteArray) { seen += "datagram:${bytes.size}" }
      override fun onUniStream(id: Long, channel: Int) { seen += "uni:$id:$channel" }
      override fun onStreamData(id: Long, bytes: ByteArray, fin: Boolean) { seen += "data:$id:${bytes.size}:$fin" }
      override fun onStats(rttMs: Long, cwnd: Long, lostPackets: Long, congestionEvents: Long) { seen += "stats:$rttMs" }
      override fun onClosed(code: Int) { seen += "closed:$code" }
    }
    val e = rig.transport.events!!
    e.onSessionLine("hi"); e.onDatagram(byteArrayOf(1, 2)); e.onUniStream(5, 2); e.onStreamData(5, byteArrayOf(1), true); e.onStats(3, 4, 5, 6)
    assertEquals(listOf("line:hi", "datagram:2", "uni:5:2", "data:5:1:true", "stats:3"), seen)
  }

  @Test fun theConnectArgumentsCanBeTamperedWithForTheDeviceSelfTest() {
    val rig = Rig()
    rig.manager.tamper = { it.copy(fp = "00".repeat(32)) }
    rig.manager.requestEcho()
    rig.manager.handle(offerFor(requestedSid(rig)))
    assertEquals("00".repeat(32), rig.transport.connectArgs!![2])
  }

  // ---- privacy: the one thing a log must never do ----

  @Test fun nothingIsLoggedThatNamesTheAddressThePortTheFingerprintTheTokenOrTheSession() {
    val rig = Rig()
    rig.manager.requestEcho()
    val sid = requestedSid(rig)
    rig.manager.handle(offerFor(sid))
    rig.transport.events!!.onConnected()
    rig.transport.events!!.onSessionLine("something the Mac said")
    rig.transport.events!!.onFailed(QuicError.TokenRejected.code)
    rig.manager.requestEcho()
    rig.manager.end()
    assertTrue(rig.logs.isNotEmpty())
    val everything = rig.logs.joinToString("\n")
    for (secret in listOf(host, port.toString(), fp, tok, sid, sid.take(8), "something the Mac said")) {
      assertFalse("a log line contains $secret", everything.contains(secret))
    }
    assertNotNull(rig.logs.firstOrNull { it.contains("TokenRejected") })
  }

  // ---- files this side sends (stage 2.5) ----

  private fun asyncEnsure(rig: Rig, timeoutMs: Long = 5_000): java.util.concurrent.Future<Boolean> =
    java.util.concurrent.Executors.newSingleThreadExecutor().submit<Boolean> { rig.manager.ensureFileSession(timeoutMs) }

  private fun fileRequestSid(rig: Rig): String {
    val deadline = System.currentTimeMillis() + 2_000
    while (rig.sent.isEmpty() && System.currentTimeMillis() < deadline) Thread.sleep(5)
    return (rig.sent.first() as QuicAction.Request).sid
  }

  @Test fun anOpenSessionIsEnoughForAFileSend() {
    val rig = connected()
    assertTrue(rig.manager.ensureFileSession(50))
    assertEquals(1, rig.sent.size) // only the echo request that opened it: nothing was asked again
  }

  @Test fun withoutASessionTheManagerAsksForAFileSessionAndTheWaitEndsWhenItIsOpen() {
    val rig = Rig()
    val waiting = asyncEnsure(rig)
    val sid = fileRequestSid(rig)
    assertEquals(QuicKind.FILE, (rig.sent.single() as QuicAction.Request).kind)
    rig.manager.handle(offerFor(sid))
    rig.transport.events!!.onConnected()
    assertTrue(waiting.get(2, java.util.concurrent.TimeUnit.SECONDS))
  }

  @Test fun theWaitEndsFalseAtOnceWhenAFileSessionCannotBeMade() {
    val rig = Rig().also { it.onLan = false }
    assertFalse(rig.manager.ensureFileSession(5_000))
    assertTrue("nobody is asked over the relay", rig.sent.isEmpty())
    assertEquals(QuicSession.State.Idle, rig.manager.state)
  }

  @Test fun theWaitEndsFalseWhenTheMacRefusesTheRequest() {
    val rig = Rig()
    val waiting = asyncEnsure(rig)
    val sid = fileRequestSid(rig)
    rig.manager.handle(QuicAction.Reject(sid, QuicRejectReason.BUSY))
    assertFalse(waiting.get(2, java.util.concurrent.TimeUnit.SECONDS))
  }

  @Test fun aBuildThatDoesNotServeFilesNeverAsks() {
    val rig = Rig(kinds = setOf(QuicKind.ECHO))
    assertFalse(rig.manager.ensureFileSession(5_000))
    assertTrue(rig.sent.isEmpty())
  }

  @Test fun twoWaitersShareOneRequest() {
    val rig = Rig()
    val first = asyncEnsure(rig)
    val sid = fileRequestSid(rig)
    val second = asyncEnsure(rig)
    Thread.sleep(100)
    assertEquals("a second caller must not send a second request", 1, rig.sent.size)
    rig.manager.handle(offerFor(sid))
    rig.transport.events!!.onConnected()
    assertTrue(first.get(2, java.util.concurrent.TimeUnit.SECONDS))
    assertTrue(second.get(2, java.util.concurrent.TimeUnit.SECONDS))
  }

  @Test fun aFileGoesToTheOpenSessionWithItsHeaderFields() {
    val rig = connected()
    val header = QuicFileStream.Header("Photos/2024", "0a1b2c3d", "image/png", 1_700_000_000L, "a.png", 4_096L)
    assertEquals(SendStart.STARTED, rig.manager.sendFile(5L, header, 42))
    assertTrue(rig.transport.calls.contains("sendFile:7:5:0a1b2c3d:a.png:Photos/2024:image/png:4096:1700000000:42"))
    assertTrue(rig.manager.cancelFile(5L))
    assertTrue(rig.transport.calls.contains("cancelFile:7:5"))
  }

  @Test fun withoutASessionAFileNeverReachesTheCoreSoTheCallerKeepsTheDescriptor() {
    val rig = Rig()
    val header = QuicFileStream.Header(null, "0a1b2c3d", "x/y", 0L, "a", 1L)
    assertEquals(SendStart.NOT_REACHED, rig.manager.sendFile(1L, header, 9))
    assertFalse(rig.transport.calls.any { it.startsWith("sendFile") })
    assertFalse(rig.manager.cancelFile(1L))
  }

  @Test fun theCoresReportsAboutSentFilesGoToTheOutboundListener() {
    val rig = connected()
    val seen = mutableListOf<String>()
    rig.manager.outbound = object : QuicFileOutEvents {
      override fun onFileProgress(key: Long, done: Long) { seen += "progress:$key:$done" }
      override fun onFileSent(key: Long, kind: Int, have: Long, ms: Long, code: Int) { seen += "sent:$key:$kind:$have:$ms:$code" }
    }
    rig.manager.onFileProgress(3L, 1_048_576L)
    rig.manager.onFileSent(3L, 0, 0L, 250L, 0)
    assertEquals(listOf("progress:3:1048576", "sent:3:0:0:250:0"), seen)
  }

  @Test fun logsOfAFileSendHoldNoNameNoIdNoPath() {
    val rig = connected()
    val header = QuicFileStream.Header("Secret/Folder", "0a1b2c3d", "image/png", 1L, "payroll.xlsx", 10L)
    rig.manager.sendFile(1L, header, 5)
    rig.manager.cancelFile(1L)
    val log = rig.logs.joinToString("\n")
    for (secret in listOf("payroll", "Secret", "0a1b2c3d", "xlsx")) assertFalse("the log must not hold $secret", log.contains(secret))
  }

  // ---- the Mac asks for the screen (stage 3.2) ----

  private class CastRig {
    var clock = 0L
    val sent = mutableListOf<QuicAction>()
    val logs = mutableListOf<String>()
    val told = mutableListOf<String>()
    val waiting = mutableListOf<Pair<Long, Runnable>>()
    val transport = FakeTransport()
    val manager = QuicManager(
      transport = transport, sendAction = { sent += it }, lanHost = { "192.168.1.10" }, onLan = { true },
      supportedKinds = setOf(QuicKind.FILE), autoAcceptKinds = setOf(QuicKind.FILE), consentKinds = setOf(QuicKind.CAST),
      log = { logs += it }, post = { it.run() }, ticker = ManualTicker(), now = { clock }, later = { ms, task -> waiting += ms to task },
    ).also {
      it.onAskUser = { kind -> told += "ask:${kind.wire}" }
      it.onStopAsking = { told += "stop" }
      it.onCastEnded = { told += "ended" }
      it.onCastConnected = { wish -> told += "picture:${wish.codecs.joinToString { c -> c.wire }}@${wish.fps}/${wish.maxRes}" }
    }
  }

  private val castSid = "00000000-0000-4000-8000-0000000000ca"

  @Test fun theUserIsAskedOnceAndTheYesOpensTheSession() {
    val rig = CastRig()
    rig.manager.handle(QuicAction.Request(castSid, QuicKind.CAST))
    assertEquals(listOf("ask:cast"), rig.told)
    assertTrue(rig.sent.isEmpty())
    var late = false
    rig.manager.userAnswered(true) { late = true }
    assertEquals(listOf<QuicAction>(QuicAction.Accept(castSid)), rig.sent)
    assertFalse(late)
    rig.manager.handle(offerFor(castSid))
    rig.transport.events!!.onConnected()
    assertEquals(listOf("ask:cast", "stop", "picture:h264@60/1080"), rig.told)
    assertEquals(QuicSession.State.Connected, rig.manager.state)
    assertTrue("a file travels on the open share", rig.manager.ensureFileSession(0))
  }

  @Test fun theMacsWishReachesTheEncoderAndOnlyOnce() {
    val rig = CastRig()
    rig.manager.handle(QuicAction.Request(castSid, QuicKind.CAST, VideoWish(listOf(VideoCodec.HEVC), fps = 30, maxRes = 720)))
    rig.manager.userAnswered(true)
    rig.manager.handle(offerFor(castSid))
    assertFalse("nothing to draw for before the session is open", rig.told.any { it.startsWith("picture") })
    rig.transport.events!!.onConnected()
    rig.transport.events!!.onConnected()
    assertEquals(listOf("picture:hevc@30/720"), rig.told.filter { it.startsWith("picture") })
  }

  @Test fun aYesForARequestThatIsGoneIsReportedAsTooLate() {
    val rig = CastRig()
    rig.manager.handle(QuicAction.Request(castSid, QuicKind.CAST))
    rig.manager.handle(QuicAction.End(castSid))
    var late = false
    rig.manager.userAnswered(true) { late = true }
    assertTrue(late)
    assertEquals(listOf("ask:cast", "stop", "ended"), rig.told)
    assertTrue(rig.sent.isEmpty())
  }

  @Test fun aFileWhileTheUserIsAskedDoesNotWaitForTheAnswer() {
    val rig = CastRig()
    rig.manager.handle(QuicAction.Request(castSid, QuicKind.CAST))
    assertFalse(rig.manager.ensureFileSession(5_000))
    assertEquals(QuicSession.State.AwaitingUser, rig.manager.state)
  }

  @Test fun stoppingHereTellsTheMacFirstAndClosesAMomentLater() {
    val rig = CastRig()
    rig.manager.handle(QuicAction.Request(castSid, QuicKind.CAST))
    rig.manager.userAnswered(true)
    rig.manager.handle(offerFor(castSid))
    rig.transport.events!!.onConnected()
    rig.manager.end()
    assertEquals(QuicAction.End(castSid), rig.sent.last())
    assertFalse("closed at once", rig.transport.calls.any { it.startsWith("close") })
    val (delay, task) = rig.waiting.single()
    assertEquals(300L, delay)
    task.run()
    assertEquals("close:7:0", rig.transport.calls.last())
    assertEquals("ended", rig.told.last())
  }

  @Test fun nothingTheShareLogsNamesTheSessionOrTheMac() {
    val rig = CastRig()
    rig.manager.handle(QuicAction.Request(castSid, QuicKind.CAST))
    rig.manager.userAnswered(true)
    rig.manager.handle(offerFor(castSid))
    rig.transport.events!!.onConnected()
    rig.manager.end()
    for (secret in listOf(castSid, host, fp, tok, port.toString())) assertFalse(rig.logs.any { secret in it })
  }
}
