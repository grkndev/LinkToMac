package expo.modules.selfadb

import expo.modules.selfadb.quic.FileTransportChoice
import expo.modules.selfadb.quic.QuicFallback
import expo.modules.selfadb.quic.QuicFallback.Settled
import org.junit.Assert.assertEquals
import org.junit.Test

/** What a sender does after a QUIC stream broke part way (stage 2.7): the rule is asked again until the link state has settled. */
class QuicFallbackTest {
  private class Clock { var now = 0L }

  private fun run(answers: List<FileTransportChoice>, cancelledAt: Int = -1, timeoutMs: Long = 20_000, intervalMs: Long = 500): Pair<Settled, Int> {
    val clock = Clock()
    var asked = 0
    val result = QuicFallback.settle(
      choose = { answers[minOf(asked++, answers.size - 1)] },
      isCancelled = { cancelledAt in 0..asked },
      timeoutMs = timeoutMs, intervalMs = intervalMs,
      sleep = { clock.now += it }, clockMs = { clock.now },
    )
    return result to asked
  }

  @Test fun theLinkMovedToTheRelayAtOnce() {
    assertEquals(Settled.WS to 1, run(listOf(FileTransportChoice.WS)))
  }

  @Test fun theLinkMovesAFewSecondsAfterTheBreakAndTheRuleIsAskedAgainUntilThen() {
    val answers = List(5) { FileTransportChoice.QUIC } + FileTransportChoice.WS
    assertEquals(Settled.WS to 6, run(answers))
  }

  @Test fun stillTheLanWhenTheTimeIsUpMeansOneMoreQuicAttempt() {
    val (settled, asked) = run(listOf(FileTransportChoice.QUIC))
    assertEquals(Settled.QUIC, settled)
    assertEquals("asked every 500 ms for 20 s, then one last time at the deadline", 41, asked)
  }

  @Test fun aBigFileThatCannotFollowIsReportedForStage28() {
    assertEquals(Settled.WAIT_FOR_LAN, run(listOf(FileTransportChoice.QUIC, FileTransportChoice.WAIT_FOR_LAN)).first)
    assertEquals(Settled.TOO_LARGE, run(listOf(FileTransportChoice.TOO_LARGE)).first)
  }

  @Test fun aCancelWhileWaitingEndsItAtOnce() {
    val (settled, asked) = run(List(100) { FileTransportChoice.QUIC }, cancelledAt = 2)
    assertEquals(Settled.CANCELLED, settled)
    assertEquals(2, asked)
  }

  @Test fun aCancelBeforeTheFirstQuestionAsksNothing() {
    val (settled, asked) = run(listOf(FileTransportChoice.WS), cancelledAt = 0)
    assertEquals(Settled.CANCELLED, settled)
    assertEquals(0, asked)
  }

  @Test fun theDefaultsAreTheOnesThePlanSays() {
    assertEquals(20_000L, QuicFallback.SETTLE_TIMEOUT_MS)
    assertEquals(500L, QuicFallback.SETTLE_INTERVAL_MS)
  }
}
