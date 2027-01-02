package expo.modules.selfadb

import expo.modules.selfadb.quic.EncoderConfig
import expo.modules.selfadb.quic.QuicManager
import expo.modules.selfadb.quic.VideoCodec
import expo.modules.selfadb.quic.VideoWish
import java.nio.ByteBuffer
import kotlin.concurrent.thread
import kotlin.random.Random

/**
 * Debug builds only (stage 3.5): how the quality follows the REAL network, without a capture and so without asking anybody. Random bytes, in frames as
 * large as an encoder would make them, go over an ordinary file session; the Mac reads and drops them, and only its acknowledgements matter here.
 *
 *   adb shell am broadcast -n <package>/expo.modules.selfadb.QuicSelfTestReceiver -a expo.modules.selfadb.VIDEO_SYNTH --ei seconds 60
 */
internal object VideoSynth {
  /** How much larger a key frame is than the others (measured with the noise pattern). */
  private const val KEY_TIMES = 12

  fun start(manager: QuicManager, seconds: Int) {
    thread(name = "video-synth") { run(manager, seconds) }
  }

  private fun run(manager: QuicManager, seconds: Int) {
    val (encodeAs, keyWanted) = manager.onEncodeAs to manager.onKeyFrameWanted
    var now = VideoWish()
    var key = true
    var asked = 0
    val lock = Any()
    try {
      if (!manager.ensureFileSession(15_000)) return ClipBus.log("synth: no session")
      manager.onKeyFrameWanted = { synchronized(lock) { key = true; asked++ } }
      manager.onEncodeAs = { next ->
        synchronized(lock) {
          key = key || next.fps != now.fps || next.maxRes != now.maxRes
          now = next
        }
        ClipBus.log("synth: ${next.kbps} kbit/s at ${next.fps} fps, ${next.maxRes}")
      }
      manager.limitVideo(VideoWish())
      val bytes = ByteBuffer.allocateDirect(4 shl 20).also { it.put(Random(1).nextBytes(it.capacity())) }
      val random = Random(2)
      val begin = System.nanoTime()
      var due = begin
      var frames = 0
      var sum = 0L
      while (System.nanoTime() - begin < seconds * 1_000_000_000L) {
        val (wish, isKey) = synchronized(lock) { (now to key).also { key = false } }
        val size = wish.kbps * 1000 / 8 / wish.fps * random.nextInt(70, 130) / 100 * if (isKey) KEY_TIMES else 1
        bytes.position(0)
        bytes.limit(size.coerceIn(1, bytes.capacity()))
        val config = if (isKey) EncoderConfig(VideoCodec.H264, wish.maxRes, wish.maxRes * 2, wish.fps, wish.kbps * 1000) else null
        if (!manager.sendFrame(bytes, System.nanoTime() / 1000, config)) break
        frames++
        sum += wish.kbps
        due += 1_000_000_000L / wish.fps
        val wait = due - System.nanoTime()
        if (wait > 0) Thread.sleep(wait / 1_000_000, (wait % 1_000_000).toInt())
      }
      ClipBus.log("synth: DONE frames=$frames asked=$asked typical=${if (frames > 0) sum / frames else 0}")
    } finally {
      manager.onEncodeAs = encodeAs
      manager.onKeyFrameWanted = keyWanted
      manager.end()
    }
  }
}
