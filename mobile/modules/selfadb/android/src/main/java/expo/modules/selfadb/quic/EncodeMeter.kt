package expo.modules.selfadb.quic

import java.nio.ByteBuffer
import java.util.Locale

/**
 * Debug builds: measures what the encoder delivers (stage 3.3), beside the frames' way to the Mac. Every ten seconds, and when asked,
 * one log line with numbers only; `quic-device-test.sh castenc` reads them.
 */
class EncodeMeter(private val log: (String) -> Unit, private val now: () -> Long = System::nanoTime) : FrameSink {
  private val samples = ArrayList<FrameSample>(40_000)
  private var config: EncoderConfig? = null
  private var bytes = 0L
  private var keys = 0
  private var sinceLine = 0L
  private var keyAskedAt = 0L
  private var lastOut = 0L
  private var changedAt = 0L

  /** The latency of every frame that came after the screen had been still for a second (ms). */
  private val wakes = ArrayList<Double>()
  private var previousPts = 0L
  private var longestGap = 0.0

  @Synchronized override fun onConfig(config: EncoderConfig) {
    log("encoder: now ${config.codec.wire} ${config.width}x${config.height} at ${config.fps} fps")
    log("encoder: ${config.bitrate / 1000} kbit/s")
    this.config = config
    changedAt = if (lastOut == 0L) 0L else now()
  }

  override fun onBitrate(bitrate: Int) = log("encoder: ${bitrate / 1000} kbit/s")

  @Synchronized override fun onFrame(data: ByteBuffer, ptsUs: Long, key: Boolean) {
    val out = now()
    val sample = FrameSample(out, ptsUs)
    if (previousPts != 0L) {
      if (ptsUs - previousPts > 1_000_000) {
        wakes += EncodeStats.latenciesMs(listOf(sample)).single()
      }
      if (samples.isNotEmpty()) longestGap = maxOf(longestGap, (ptsUs - previousPts) / 1000.0)
    }
    previousPts = ptsUs
    if (samples.size >= 60_000) samples.clear() // about a quarter of an hour: enough to measure, not to fill the memory
    samples += sample
    bytes += data.remaining()
    if (key) {
      keys++
      if (keyAskedAt != 0L) log("encoder: key frame after ${(out - keyAskedAt) / 1_000_000} ms")
      keyAskedAt = 0L
    }
    if (changedAt != 0L) log("encoder: first frame ${(out - changedAt) / 1_000_000} ms after the change")
    changedAt = 0L
    lastOut = out
    if (sinceLine == 0L) sinceLine = out
    if (out - sinceLine > 10_000_000_000) {
      sinceLine = out
      report(steady = false)
    }
  }

  @Synchronized fun keyAsked() {
    keyAskedAt = now()
  }

  /** Forget what was measured so far. */
  @Synchronized fun restart() {
    samples.clear()
    bytes = 0
    keys = 0
    wakes.clear()
    longestGap = 0.0
    log("encoder: measuring from here")
  }

  /** [steady]: the screen changed all the time, so a gap is a dropped frame. */
  @Synchronized fun report(steady: Boolean) {
    val s = EncodeStats.summarize(samples, 1000.0 / (config?.fps ?: 60), steady)
    log(
      String.format(
        Locale.ROOT, "encoder: STATS frames=%d fps=%.1f median=%.1f p95=%.1f p99=%.1f max=%.1f dropped=%d keys=%d kbps=%d woke=%d wake_median=%.1f slowest_wake=%.1f gap=%.1f",
        s.frames, s.effectiveFps, s.medianMs, s.p95Ms, s.p99Ms, s.maxMs, s.droppedFrames, keys,
        if (s.durationSec > 0) (bytes * 8 / s.durationSec / 1000).toLong() else 0L, wakes.size, EncodeStats.median(wakes), wakes.maxOrNull() ?: 0.0, longestGap,
      ),
    )
  }
}
