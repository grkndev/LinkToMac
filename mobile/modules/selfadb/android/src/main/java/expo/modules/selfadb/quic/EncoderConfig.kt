package expo.modules.selfadb.quic

import android.media.MediaCodecInfo
import android.media.MediaFormat
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** What one encoder of this phone can do, as far as choosing a picture needs it. */
data class EncoderLimits(
  val codec: VideoCodec,
  val maxWidth: Int,
  val maxHeight: Int,
  val widthStep: Int = 2,
  val heightStep: Int = 2,
  val minWidth: Int = 2,
  val minHeight: Int = 2,
)

/** What is being encoded right now. */
data class EncoderConfig(val codec: VideoCodec, val width: Int, val height: Int, val fps: Int, val bitrate: Int) {
  /** The running encoder can stay: at most its bitrate changes, which it takes while it runs (stage 3.5). */
  fun samePicture(other: EncoderConfig?): Boolean = other != null && copy(bitrate = other.bitrate) == other
}

/** From the screen, the wish and the encoders to ONE config (stage 3.3). Pure; `ScreenEncoder` carries it out. */
object EncoderPlan {
  private val BITRATE = 300_000..20_000_000
  private const val FPS_HEADROOM = 2f

  /**
   * How fast the encoder should be ready to work, not how many frames come; Android's own value for "as fast as you can". Measured on the S24 in three
   * rounds on a 120 and a 60 Hz panel (stage 3.3): it won every round, and the first frame after a still screen came after 18 ms instead of 35. Twice
   * the frame rate (120) changed nothing that could be told from chance.
   */
  private const val AS_FAST_AS_POSSIBLE = 32_767

  /**
   * The picture keeps the screen's shape (or the shared app's window's) and is enlarged only when the encoder cannot make one so small: its short side
   * is at most `maxRes`, its sides fit the encoder and fall on the encoder's steps. The first wished codec this phone can encode wins; H.264 stands in when none of them is there. Null: no encoder at all.
   */
  fun choose(screenWidth: Int, screenHeight: Int, wish: VideoWish, encoders: List<EncoderLimits>): EncoderConfig? {
    if (screenWidth <= 0 || screenHeight <= 0) return null
    val limits = (wish.codecs + VideoCodec.H264).firstNotNullOfOrNull { codec -> encoders.firstOrNull { it.codec == codec } } ?: return null
    val wanted = minOf(1.0, wish.maxRes.toDouble() / min(screenWidth, screenHeight))
    val least = max(limits.minWidth.toDouble() / screenWidth, limits.minHeight.toDouble() / screenHeight)
    val scale = minOf(max(wanted, least), limits.maxWidth.toDouble() / screenWidth, limits.maxHeight.toDouble() / screenHeight)
    val width = max(onStep(screenWidth * scale, limits.widthStep), limits.minWidth)
    val height = max(onStep(screenHeight * scale, limits.heightStep), limits.minHeight)
    // A picture that comes out smaller than asked for (a small screen) needs less in proportion.
    val side = min(width, height)
    val share = min(1.0, side.toDouble() / wish.maxRes)
    val kbps = wish.maxKbps?.let { it * share * share } ?: VideoWish.typicalKbps(side, wish.fps).toDouble()
    val bitrate = (kbps * 1000).roundToInt().coerceIn(BITRATE)
    return EncoderConfig(limits.codec, width, height, wish.fps, bitrate)
  }

  /** The largest multiple of [step] within [value], and even: video has no odd sides. The little extra is for 1079.9999 meaning 1080. */
  private fun onStep(value: Double, step: Int): Int {
    val even = if (step % 2 == 0) step else step * 2
    return max(1, ((value + 0.001) / even).toInt()) * even
  }

  fun mime(codec: VideoCodec): String = when (codec) {
    VideoCodec.H264 -> MediaFormat.MIMETYPE_VIDEO_AVC
    VideoCodec.HEVC -> MediaFormat.MIMETYPE_VIDEO_HEVC
  }

  /** The `MediaFormat` keys beyond type and size. Values are Int, Long or Float, and the type matters (see the frame-rate cap). */
  /** [rushed]: ask the encoder to work as fast as it can. Some encoders refuse to be set up that way; then once more without (see `ScreenEncoder`). */
  fun keys(config: EncoderConfig, rushed: Boolean = true): Map<String, Number> = mapOf(
    MediaFormat.KEY_COLOR_FORMAT to MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
    MediaFormat.KEY_BIT_RATE to config.bitrate,
    MediaFormat.KEY_BITRATE_MODE to MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR,
    MediaFormat.KEY_FRAME_RATE to config.fps,
    // A key frame is big and slow (34 ms against 22): rarely by itself, at once when asked for.
    MediaFormat.KEY_I_FRAME_INTERVAL to 10,
    MediaFormat.KEY_MAX_B_FRAMES to 0,
    MediaFormat.KEY_PROFILE to when (config.codec) {
      VideoCodec.H264 -> MediaCodecInfo.CodecProfileLevel.AVCProfileHigh
      VideoCodec.HEVC -> MediaCodecInfo.CodecProfileLevel.HEVCProfileMain
    },
    // The parameter sets travel with every key frame, so a viewer can start at any of them.
    MediaFormat.KEY_PREPEND_HEADER_TO_SYNC_FRAMES to 1,
    MediaFormat.KEY_LOW_LATENCY to 1,
    MediaFormat.KEY_PRIORITY to 0,
    // A FLOAT: as an integer it is ignored and the panel's 120 frames a second reach the encoder (stage 0.8, finding 69). And a little above the
    // wish: exactly 60 on a panel that runs at 60 throws away every frame that comes a moment early (measured: 1 to 2 in a hundred).
    MediaFormat.KEY_MAX_FPS_TO_ENCODER to config.fps + FPS_HEADROOM,
    // A screen that stops changing repeats its last frame for about a second, then nothing comes (finding 71).
    MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER to 100_000L,
  ) + if (rushed) mapOf(MediaFormat.KEY_OPERATING_RATE to AS_FAST_AS_POSSIBLE) else emptyMap()
}
