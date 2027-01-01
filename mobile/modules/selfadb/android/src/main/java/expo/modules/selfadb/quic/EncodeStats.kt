package expo.modules.selfadb.quic

import kotlin.math.ceil
import kotlin.math.roundToInt

/**
 * One encoded frame as the collector saw it: when its output buffer was received (`System.nanoTime()`, CLOCK_MONOTONIC) and the frame's
 * presentation time (`BufferInfo.presentationTimeUs`; for Surface input this is the SurfaceFlinger timestamp, also CLOCK_MONOTONIC).
 */
data class FrameSample(val outNs: Long, val ptsUs: Long)

data class EncodeSummary(
  val frames: Int,
  val medianMs: Double,
  val p95Ms: Double,
  val p99Ms: Double,
  val maxMs: Double,
  val minMs: Double,
  val effectiveFps: Double,
  val droppedFrames: Int,
  val ptsNonMonotonic: Int,
  val negativeLatencies: Int,
  val durationSec: Double,
)

/** Pure statistics of an encode-latency run (measured in stage 0.8, used since 3.3); nothing here touches Android, so it runs as a plain JVM test. */
object EncodeStats {
  /** Per frame: output received minus presentation time, in milliseconds. */
  fun latenciesMs(samples: List<FrameSample>): List<Double> = samples.map { (it.outNs - it.ptsUs * 1000L) / 1e6 }

  /** Nearest-rank percentile of an ascending list (p in 0..1): the value at rank ceil(p x n), the minimum for p = 0. */
  fun percentile(sorted: List<Double>, p: Double): Double {
    if (sorted.isEmpty()) return 0.0
    val rank = ceil(p * sorted.size).toInt().coerceIn(1, sorted.size)
    return sorted[rank - 1]
  }

  fun median(values: List<Double>): Double {
    if (values.isEmpty()) return 0.0
    val s = values.sorted()
    val mid = s.size / 2
    return if (s.size % 2 == 1) s[mid] else (s[mid - 1] + s[mid]) / 2.0
  }

  /**
   * `steady` = the content changes all the time, so a gap in the presentation times means missing frames; for static content (the
   * encoder only repeats a frame now and then) gaps are expected and no drops are counted. A drop is counted per frame slot of a gap
   * above [dropGapFactor] frame intervals, measured against the highest presentation time seen so far. The default is 1.8, not 1.5:
   * with the panel at 120 Hz and the encoder input capped to 60 fps, the cap picks every second source frame but sometimes one more or
   * less, so ordinary gaps are up to 27.1 ms = 1.63 intervals (measured: 63 of 1196 frames in 20 s), while ONE missing frame is a gap of
   * 2.0 intervals (33.3 ms). 1.8 (30 ms) sits between the two.
   */
  fun summarize(samples: List<FrameSample>, frameIntervalMs: Double, steady: Boolean, dropGapFactor: Double = 1.8): EncodeSummary {
    if (samples.isEmpty()) return EncodeSummary(0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0, 0, 0, 0.0)
    val lat = latenciesMs(samples)
    val sorted = lat.sorted()
    var dropped = 0
    var nonMonotonic = 0
    var maxPts = samples.first().ptsUs
    for (i in 1 until samples.size) {
      val pts = samples[i].ptsUs
      if (pts <= samples[i - 1].ptsUs) nonMonotonic++
      if (pts > maxPts) {
        val gapMs = (pts - maxPts) / 1000.0
        if (steady && gapMs > dropGapFactor * frameIntervalMs) dropped += (gapMs / frameIntervalMs).roundToInt() - 1
        maxPts = pts
      }
    }
    val spanSec = (maxPts - samples.minOf { it.ptsUs }) / 1e6
    return EncodeSummary(
      frames = samples.size,
      medianMs = median(lat),
      p95Ms = percentile(sorted, 0.95),
      p99Ms = percentile(sorted, 0.99),
      maxMs = sorted.last(),
      minMs = sorted.first(),
      effectiveFps = if (samples.size > 1 && spanSec > 0) (samples.size - 1) / spanSec else 0.0,
      droppedFrames = dropped,
      ptsNonMonotonic = nonMonotonic,
      negativeLatencies = lat.count { it < 0 },
      durationSec = spanSec,
    )
  }

  /** A median that is negative or seconds long is a clock mismatch (or a bad timestamp), not an encoder. */
  fun clockLooksWrong(medianMs: Double): Boolean = medianMs < 0.0 || medianMs > 5_000.0
}
