package expo.modules.selfadb

import org.junit.Assert.assertEquals
import org.junit.Test

class LatestOnlyTest {
  private var clock = 0L
  private val timers = ArrayList<Pair<Long, () -> Unit>>()
  private val shown = ArrayList<Pair<Long, String>>()
  private val gate = LatestOnly(intervalMs = 1_000, now = { clock }, schedule = { delay, run -> timers += (clock + delay) to run })

  private fun submit(text: String) = gate.submit { shown += clock to text }

  private fun advanceTo(time: Long) {
    while (true) {
      val next = timers.filter { it.first <= time }.minByOrNull { it.first } ?: break
      timers.remove(next)
      clock = next.first
      next.second()
    }
    clock = time
  }

  @Test fun fiftyFilesInTwoSecondsEndAtFiftyWithFewPosts() {
    for (i in 1..50) { advanceTo(i * 40L); submit("$i files") }
    advanceTo(10_000)
    assertEquals("50 files", shown.last().second)
    assertEquals(3, shown.size)
    shown.zipWithNext().forEach { (a, b) -> assertEquals(true, b.first - a.first >= 1_000) }
    assertEquals("nothing is left to run", 0, timers.size)
  }

  @Test fun theFirstAndALateOneRunAtOnce() {
    submit("1")
    assertEquals(listOf(0L to "1"), shown)
    advanceTo(5_000)
    submit("2")
    assertEquals(listOf(0L to "1", 5_000L to "2"), shown)
    assertEquals(0, timers.size)
  }

  @Test fun oneThatComesTooEarlyIsShownWhenTheIntervalIsOver() {
    submit("1"); advanceTo(300); submit("2")
    assertEquals(1, shown.size)
    advanceTo(1_000)
    assertEquals(listOf(0L to "1", 1_000L to "2"), shown)
  }
}
