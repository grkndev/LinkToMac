package expo.modules.selfadb

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ProgressGateTest {
  @Test
  fun the_first_one_passes_and_then_one_per_interval() {
    var clock = 5_000L
    val gate = ProgressGate(300) { clock }
    val passed = (0 until 1_000 step 100).filter { clock = 5_000L + it; gate.pass() }
    assertEquals(listOf(0, 300, 600, 900), passed)
  }

  @Test
  fun no_second_holds_more_than_four_however_many_files_a_batch_has() {
    var clock = 0L
    val gate = ProgressGate { clock }
    // 200 small files, one every 20 ms, each asking twice.
    val passed = ArrayList<Long>()
    for (file in 0 until 200) {
      clock = file * 20L
      repeat(2) { if (gate.pass()) passed += clock }
    }
    for (from in 0L..4_000L) assertTrue(passed.count { it in from until from + 1_000 } <= 4)
    assertTrue("progress still moves", passed.size >= 12)
  }
}
