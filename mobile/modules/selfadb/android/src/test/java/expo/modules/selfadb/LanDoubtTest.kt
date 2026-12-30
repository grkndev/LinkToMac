package expo.modules.selfadb

import expo.modules.selfadb.quic.LanDoubt
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** A Mac that fell asleep without a goodbye (plan stage 2.11). The Mac's `LanDoubtTests` pins the same rule. */
class LanDoubtTest {
  private val mib = 1L shl 20

  @Test fun aMacThatDoesNotAnswerIsWaitedForHoweverOftenItHappens() {
    val doubt = LanDoubt()
    repeat(50) { assertTrue(doubt.mayWait("a", 0, answered = false)) }
  }

  @Test fun aMacThatAnswersIsTriedAgainButNotForEver() {
    val doubt = LanDoubt()
    assertTrue(doubt.mayWait("a", 5 * mib, answered = true))
    assertTrue(doubt.mayWait("a", 5 * mib, answered = true))
    assertFalse("the third time in a row without progress", doubt.mayWait("a", 5 * mib, answered = true))
    assertTrue("a send the user starts again begins afresh", doubt.mayWait("a", 5 * mib, answered = true))
  }

  @Test fun progressStartsTheCountAgainAndOneByteLessDoesNot() {
    val doubt = LanDoubt()
    doubt.mayWait("a", 0, answered = true)
    doubt.mayWait("a", mib - 1, answered = true)
    assertFalse(doubt.mayWait("a", mib - 1, answered = true))
    doubt.mayWait("b", 0, answered = true)
    doubt.mayWait("b", 0, answered = true)
    assertTrue(doubt.mayWait("b", mib, answered = true))
    assertTrue(doubt.mayWait("b", mib, answered = true))
    assertFalse(doubt.mayWait("b", mib, answered = true))
  }

  @Test fun aSleepInBetweenClearsTheCount() {
    val doubt = LanDoubt()
    doubt.mayWait("a", 0, answered = true)
    doubt.mayWait("a", 0, answered = true)
    assertTrue(doubt.mayWait("a", 0, answered = false))
    assertTrue(doubt.mayWait("a", 0, answered = true))
    assertTrue(doubt.mayWait("a", 0, answered = true))
    assertFalse(doubt.mayWait("a", 0, answered = true))
  }

  @Test fun filesAreCountedApart() {
    val doubt = LanDoubt()
    repeat(2) { doubt.mayWait("a", 0, answered = true) }
    assertTrue(doubt.mayWait("b", 0, answered = true))
    assertFalse(doubt.mayWait("a", 0, answered = true))
  }

  private fun await(answersAt: Long?, cancelledAt: Long = Long.MAX_VALUE): Pair<Boolean, Long> {
    var now = 0L
    val ok = LanDoubt.awaitAnswer(
      before = 4, joins = { if (answersAt != null && now >= answersAt) 5 else 4 }, isCancelled = { now >= cancelledAt },
      sleep = { now += it }, clockMs = { now },
    )
    return ok to now
  }

  @Test fun theWaitForAnAnswerEndsWithIt() {
    assertEquals(true to 0L, await(0))
    assertEquals(true to 1_000L, await(1_000))
    assertEquals(true to 10_000L, await(10_000))
    assertEquals(false to 10_000L, await(null))
    assertEquals(false to 600L, await(null, cancelledAt = 600))
  }

  @Test fun theNumbersMatchTheMac() {
    assertEquals(3, LanDoubt.MAX_STRIKES)
    assertEquals(mib, LanDoubt.MIN_PROGRESS)
    assertEquals(10_000L, LanDoubt.ANSWER_TIMEOUT_MS)
  }
}
