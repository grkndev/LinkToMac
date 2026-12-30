package expo.modules.selfadb

import expo.modules.selfadb.quic.FileOut
import expo.modules.selfadb.quic.QuicFileSender
import expo.modules.selfadb.quic.QuicFileSender.Outcome
import expo.modules.selfadb.quic.QuicFileStream.Header
import expo.modules.selfadb.quic.QuicFileStream.WireError
import expo.modules.selfadb.quic.SendStart
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The phone's QUIC file sender (stage 2.5): the blocking send, its outcomes, the cancel and the descriptor's owner, over a fake session. */
class QuicFileSenderTest {
  private val header = Header("Secret/Folder", "0a1b2c3d", "application/pdf", 1_700_000_000L, "payroll.pdf", 5_000_000L)

  private class FakeOut : FileOut {
    var session = true
    var start = SendStart.STARTED
    val calls = mutableListOf<String>()
    var onStarted: (Long) -> Unit = {}
    override fun ensureFileSession(timeoutMs: Long): Boolean { calls += "ensure"; return session }
    override fun sendFile(key: Long, header: Header, fd: Int): SendStart { calls += "send:$key:$fd"; if (start == SendStart.STARTED) onStarted(key); return start }
    override fun cancelFile(key: Long): Boolean { calls += "cancel:$key"; return true }
  }

  private class Rig {
    val out = FakeOut()
    val closed = mutableListOf<Int>()
    val logs = mutableListOf<String>()
    val sender = QuicFileSender(out, closeFd = { closed += it }, log = { logs += it })
  }

  private fun later(block: () -> Unit) = Thread { Thread.sleep(40); block() }.start()

  private fun send(rig: Rig, cancelled: () -> Boolean = { false }, progress: (Long) -> Unit = {}, openFd: () -> Int = { 17 }) =
    rig.sender.send(header, openFd, cancelled, progress, sessionWaitMs = 100)

  @Test fun aDeliveredFileReturnsWhatTheMacHeldAndTheTime() {
    val rig = Rig()
    rig.out.onStarted = { key -> later { rig.sender.onFileProgress(key, 1_000); rig.sender.onFileSent(key, 0, 1_048_576, 321, 0) } }
    assertEquals(Outcome.Delivered(1_048_576, 321), send(rig))
    assertTrue(rig.closed.isEmpty())
  }

  @Test fun progressIsReportedOnTheCallingThreadAndOnlyForNewValues() {
    val rig = Rig()
    val caller = Thread.currentThread()
    val seen = mutableListOf<Long>()
    rig.out.onStarted = { key ->
      Thread {
        Thread.sleep(30); rig.sender.onFileProgress(key, 100)
        Thread.sleep(300); rig.sender.onFileProgress(key, 100); rig.sender.onFileProgress(key, 50) // a repeat and a step back change nothing
        Thread.sleep(300); rig.sender.onFileProgress(key, 900)
        Thread.sleep(300); rig.sender.onFileSent(key, 0, 0, 1, 0)
      }.start()
    }
    send(rig, progress = { assertEquals(caller, Thread.currentThread()); seen += it })
    assertEquals(listOf(100L, 900L), seen)
  }

  @Test fun theMacsRefusalCarriesItsCodeAndANewerCodeIsNull() {
    for ((number, expected) in listOf(1 to WireError.SPACE, 2 to WireError.BUSY, 3 to WireError.BAD_ID, 4 to WireError.WRITE, 5 to WireError.TOO_MANY, 6 to WireError.BAD_HEADER, 7 to WireError.SIZE, 99 to null)) {
      val rig = Rig()
      rig.out.onStarted = { key -> later { rig.sender.onFileSent(key, 1, 0, 0, number) } }
      assertEquals(Outcome.Refused(expected), send(rig))
    }
  }

  @Test fun aBrokenStreamIsBrokenAndACancelVerdictIsCancelled() {
    val broke = Rig().also { r -> r.out.onStarted = { key -> later { r.sender.onFileSent(key, 3, 0, 0, 0) } } }
    assertEquals(Outcome.Broke, send(broke))
    val cancelled = Rig().also { r -> r.out.onStarted = { key -> later { r.sender.onFileSent(key, 2, 0, 0, 0) } } }
    assertEquals(Outcome.Cancelled, send(cancelled))
  }

  @Test fun theCancelFlagStopsTheCoreOnceAndTheVerdictEndsTheWait() {
    val rig = Rig()
    val flag = java.util.concurrent.atomic.AtomicBoolean(false)
    rig.out.onStarted = { key -> later { flag.set(true); Thread.sleep(500); rig.sender.onFileSent(key, 2, 0, 0, 0) } }
    assertEquals(Outcome.Cancelled, send(rig, cancelled = { flag.get() }))
    assertEquals("the core is told once however long the verdict takes", 1, rig.out.calls.count { it.startsWith("cancel") })
  }

  @Test fun aCancelBeforeTheStartNeverOpensAnythingOrAsksForASession() {
    val rig = Rig()
    var opened = false
    assertEquals(Outcome.Cancelled, send(rig, cancelled = { true }, openFd = { opened = true; 3 }))
    assertFalse(opened)
    assertTrue(rig.out.calls.isEmpty())
  }

  @Test fun noSessionMeansNothingIsOpenedAndTheCallerChoosesAnotherWay() {
    val rig = Rig().also { it.out.session = false }
    var opened = false
    assertEquals(Outcome.NoSession, send(rig, openFd = { opened = true; 3 }))
    assertFalse("a file is not opened for a send that cannot happen", opened)
  }

  @Test fun aDescriptorThatNeverReachedTheCoreIsClosedHereExactlyOnce() {
    val rig = Rig().also { it.out.start = SendStart.NOT_REACHED }
    assertEquals(Outcome.NoSession, send(rig))
    assertEquals(listOf(17), rig.closed)
  }

  @Test fun aDescriptorTheCoreAlreadyClosedIsNotClosedAgain() {
    val rig = Rig().also { it.out.start = SendStart.CLOSED }
    assertEquals(Outcome.NoSession, send(rig))
    assertTrue("closing a number the core already closed could close somebody else's file", rig.closed.isEmpty())
  }

  @Test fun aSourceThatCannotBeOpenedIsUnreadableAndNothingIsSent() {
    val rig = Rig()
    assertEquals(Outcome.Unreadable, send(rig, openFd = { throw java.io.IOException("gone") }))
    assertEquals(Outcome.Unreadable, send(rig, openFd = { throw SecurityException("grant ran out") }))
    assertTrue(rig.out.calls.none { it.startsWith("send") })
  }

  @Test fun everySendGetsItsOwnKeyAndAReportForAnotherKeyIsIgnored() {
    val rig = Rig()
    val keys = mutableListOf<Long>()
    rig.out.onStarted = { key -> keys += key; later { rig.sender.onFileSent(key + 1000, 0, 0, 0, 0); rig.sender.onFileSent(key, 0, 0, 7, 0) } }
    assertEquals(Outcome.Delivered(0, 7), send(rig))
    assertEquals(Outcome.Delivered(0, 7), send(rig))
    assertEquals(2, keys.toSet().size)
  }

  @Test fun theLogNamesNoFileNoFolderNoId() {
    val rig = Rig()
    rig.out.onStarted = { key -> later { rig.sender.onFileSent(key, 0, 0, 1, 0) } }
    send(rig)
    val log = rig.logs.joinToString("\n")
    assertTrue(log.isNotEmpty())
    for (secret in listOf("payroll", "Secret", "0a1b2c3d")) assertFalse(log.contains(secret))
  }

  @Test fun rawBytesBecomeTheChunkCountTheScreensAlreadyShow() {
    val chunk = FileFrame.CHUNK_RAW_BYTES
    assertEquals(0, QuicFileSender.chunksFor(0, 10, chunk))
    assertEquals(0, QuicFileSender.chunksFor(chunk - 1L, 10, chunk))
    assertEquals(1, QuicFileSender.chunksFor(chunk.toLong(), 10, chunk))
    assertEquals(10, QuicFileSender.chunksFor(Long.MAX_VALUE, 10, chunk))
    assertEquals(0, QuicFileSender.chunksFor(-5, 10, chunk))
  }
}
