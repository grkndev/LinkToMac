package expo.modules.selfadb

import expo.modules.selfadb.quic.EncodeStats
import expo.modules.selfadb.quic.FrameSample
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class EncodeStatsTest {
  private val eps = 1e-6

  /** `count` frames at `fps`, each leaving the encoder `latencyMs` after its presentation time. */
  private fun steady(count: Int, fps: Int, latencyMs: Double, startPtsUs: Long = 1_000_000_000L): List<FrameSample> =
    (0 until count).map { i ->
      val ptsUs = startPtsUs + i * 1_000_000L / fps
      FrameSample(outNs = ptsUs * 1000L + (latencyMs * 1e6).toLong(), ptsUs = ptsUs)
    }

  @Test fun latencyIsOutputTimeMinusPresentationTime() {
    val l = EncodeStats.latenciesMs(listOf(FrameSample(outNs = 5_000_000_000L, ptsUs = 4_988_000L)))
    assertEquals(12.0, l.single(), eps)
  }

  @Test fun nearestRankPercentiles() {
    val sorted = (1..100).map { it.toDouble() }
    assertEquals(50.0, EncodeStats.percentile(sorted, 0.50), eps)
    assertEquals(95.0, EncodeStats.percentile(sorted, 0.95), eps)
    assertEquals(99.0, EncodeStats.percentile(sorted, 0.99), eps)
    assertEquals(100.0, EncodeStats.percentile(sorted, 1.0), eps)
    assertEquals(1.0, EncodeStats.percentile(sorted, 0.0), eps)
  }

  @Test fun theRankIsRoundedUpWhenItIsNotAWholeNumber() {
    val ten = (1..10).map { it.toDouble() }
    assertEquals(10.0, EncodeStats.percentile(ten, 0.95), eps)   // rank 9.5 -> 10th value
    assertEquals(5.0, EncodeStats.percentile(ten, 0.45), eps)    // rank 4.5 -> 5th value
    assertEquals(7.0, EncodeStats.percentile(listOf(7.0), 0.99), eps)
  }

  @Test fun medianAveragesTheTwoMiddleValuesOfAnEvenCount() {
    assertEquals(2.5, EncodeStats.median(listOf(4.0, 1.0, 3.0, 2.0)), eps)
    assertEquals(3.0, EncodeStats.median(listOf(5.0, 1.0, 3.0)), eps)
  }

  @Test fun aSteadyStreamSummarisesToItsLatencyAndFrameRate() {
    val s = EncodeStats.summarize(steady(600, 60, 12.0), frameIntervalMs = 1000.0 / 60, steady = true)
    assertEquals(600, s.frames)
    assertEquals(12.0, s.medianMs, 0.001)
    assertEquals(12.0, s.p95Ms, 0.001)
    assertEquals(12.0, s.p99Ms, 0.001)
    assertEquals(12.0, s.maxMs, 0.001)
    assertEquals(0, s.droppedFrames)
    assertEquals(0, s.ptsNonMonotonic)
    assertEquals(0, s.negativeLatencies)
    assertEquals(60.0, s.effectiveFps, 0.2)
    assertEquals(9.98, s.durationSec, 0.05)
  }

  @Test fun missingFramesAreCountedFromTheGapInThePresentationTimes() {
    val all = steady(100, 60, 10.0)
    val gapped = all.take(40) + all.drop(44)   // 4 frames missing in a row
    val s = EncodeStats.summarize(gapped, frameIntervalMs = 1000.0 / 60, steady = true)
    assertEquals(4, s.droppedFrames)
  }

  @Test fun theFrameRateCapPicksSourceFramesUnevenlyAndThatIsNotADrop() {
    // 60 fps cap on a 120 Hz source: neighbouring frames are 8.3, 16.7 or (measured, at most) 27.1 ms apart
    var pts = 1_000_000_000L
    val frames = ArrayList<FrameSample>()
    val gapsUs = longArrayOf(16_667, 16_667, 27_100, 8_333, 16_667, 16_667, 16_667, 25_000, 8_333, 16_667)
    for (i in 0 until 100) {
      frames.add(FrameSample(outNs = pts * 1000L + 20_000_000L, ptsUs = pts))
      pts += gapsUs[i % gapsUs.size]
    }
    assertEquals(0, EncodeStats.summarize(frames, frameIntervalMs = 1000.0 / 60, steady = true).droppedFrames)
    // the old 1.5 threshold would have counted the 27.1 ms gaps as drops
    assertTrue(EncodeStats.summarize(frames, frameIntervalMs = 1000.0 / 60, steady = true, dropGapFactor = 1.5).droppedFrames > 0)
  }

  @Test fun aRealDropIsStillCounted() {
    // 4 source intervals (33 ms) = exactly one frame missing
    val frames = listOf(FrameSample(0L + 20_000_000L, 0L), FrameSample(16_667_000L + 20_000_000L, 16_667L), FrameSample(50_000_000L + 20_000_000L, 50_000L))
    assertEquals(1, EncodeStats.summarize(frames, frameIntervalMs = 1000.0 / 60, steady = true).droppedFrames)
  }

  @Test fun aGapBelowOneAndAHalfIntervalsIsJitterNotADrop() {
    val frames = steady(10, 60, 10.0).toMutableList()
    // push one frame 40 % of an interval late: 1.4 intervals between neighbours, still jitter
    frames[5] = frames[5].copy(ptsUs = frames[5].ptsUs + 6_667L)
    val s = EncodeStats.summarize(frames, frameIntervalMs = 1000.0 / 60, steady = true)
    assertEquals(0, s.droppedFrames)
  }

  @Test fun staticContentLegitimatelyHasBigGaps() {
    val all = steady(100, 60, 10.0)
    val gapped = all.take(40) + all.drop(80)
    val s = EncodeStats.summarize(gapped, frameIntervalMs = 1000.0 / 60, steady = false)
    assertEquals(0, s.droppedFrames)
    assertEquals(60, s.frames)   // 40 + the last 20 of 100
  }

  @Test fun aPresentationTimeThatGoesBackwardsIsCounted() {
    val frames = steady(10, 60, 10.0).toMutableList()
    frames[6] = frames[6].copy(ptsUs = frames[3].ptsUs)
    val s = EncodeStats.summarize(frames, frameIntervalMs = 1000.0 / 60, steady = true)
    assertEquals(1, s.ptsNonMonotonic)   // exactly one backwards step, at index 6
  }

  @Test fun negativeLatenciesAreCountedAndKeptOutOfNothing() {
    val frames = listOf(
      FrameSample(outNs = 10_000_000_000L, ptsUs = 10_010_000L),   // −10 ms: clock mismatch or a bad stamp
      FrameSample(outNs = 10_030_000_000L, ptsUs = 10_020_000L),   // +10 ms
    )
    val s = EncodeStats.summarize(frames, frameIntervalMs = 16.7, steady = false)
    assertEquals(1, s.negativeLatencies)
    assertEquals(0.0, s.medianMs, 1e-3)   // median of −10 and +10: the negatives stay in the numbers, they are only flagged
  }

  @Test fun anEmptyRunSummarisesWithoutFailing() {
    val s = EncodeStats.summarize(emptyList(), frameIntervalMs = 16.7, steady = true)
    assertEquals(0, s.frames)
    assertEquals(0.0, s.medianMs, eps)
    assertEquals(0.0, s.effectiveFps, eps)
    assertEquals(0, s.droppedFrames)
  }

  @Test fun aSingleFrameHasNoFrameRate() {
    val s = EncodeStats.summarize(steady(1, 60, 5.0), frameIntervalMs = 16.7, steady = true)
    assertEquals(1, s.frames)
    assertEquals(0.0, s.effectiveFps, eps)
    assertEquals(5.0, s.medianMs, 0.001)
  }

  @Test fun aClockMismatchIsRecognisedByAHugeOrNegativeMedian() {
    assertTrue(EncodeStats.clockLooksWrong(medianMs = -300.0))
    assertTrue(EncodeStats.clockLooksWrong(medianMs = 8_000.0))
    assertFalse(EncodeStats.clockLooksWrong(medianMs = 12.0))
    assertFalse(EncodeStats.clockLooksWrong(medianMs = 0.0))
  }
}
