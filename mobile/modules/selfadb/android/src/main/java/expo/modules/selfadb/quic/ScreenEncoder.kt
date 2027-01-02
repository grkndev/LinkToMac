package expo.modules.selfadb.quic

import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.os.SystemClock
import android.view.Surface
import expo.modules.selfadb.ClipBus
import java.nio.ByteBuffer

/** Where the encoded picture goes. Called on the encoder's thread. */
interface FrameSink {
  /** Before the first frame of every encoder: at the start and after every change of the picture's size. */
  fun onConfig(config: EncoderConfig)

  /** The running encoder got another bitrate (bit/s). */
  fun onBitrate(bitrate: Int) {}

  /** One encoded frame; [data] is valid during the call only. [ptsUs] is on the clock of `System.nanoTime()`. A key frame carries its parameter sets. */
  fun onFrame(data: ByteBuffer, ptsUs: Long, key: Boolean)
}

/**
 * The phone's screen as video (stage 3.3): a virtual display that draws into a hardware encoder's input surface.
 *
 * **One virtual display per projection** is all Android allows, so a rotation keeps it: it is resized and gets a new encoder's surface, and the old
 * encoder goes. An encoder that fails is replaced the same way, a few times ([EncoderRetry]). Everything runs on one thread of its own, and a late frame of
 * a replaced encoder is dropped (`generation`).
 */
class ScreenEncoder(
  private val projection: MediaProjection,
  private val densityDpi: Int,
  private var wish: VideoWish,
  private val sink: FrameSink,
  /** It is over and will not come back. Once, on the encoder's thread. */
  private val onFailed: () -> Unit,
) {
  private val thread = HandlerThread("screen-encoder", Process.THREAD_PRIORITY_URGENT_DISPLAY).also { it.start() }
  private val handler = Handler(thread.looper)

  private var virtual: VirtualDisplay? = null
  private var codec: MediaCodec? = null
  private var surface: Surface? = null
  private var config: EncoderConfig? = null
  private var generation = 0
  private var screenWidth = 0
  private var screenHeight = 0
  private var keyWanted = false
  private var lastFrameAt = 0L
  private var closed = false
  private val retry = EncoderRetry()

  private val encoders: Map<VideoCodec, MediaCodecInfo> by lazy {
    val all = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { it.isEncoder && it.isHardwareAccelerated }
    VideoCodec.values().mapNotNull { c -> all.firstOrNull { EncoderPlan.mime(c) in it.supportedTypes }?.let { c to it } }.toMap()
  }

  /** The screen's size in pixels, as it is now: at the start, and whenever it changes. The encoder is replaced only when the picture does. */
  fun screenIs(width: Int, height: Int) {
    handler.post { guarded { adapt(width, height) } }
  }

  /**
   * The next frame is to be a key frame. On a still screen no frame is coming that could be one, so the virtual display loses its surface and gets
   * it back, which makes the system draw the screen once more: at once when nothing has come for a while, otherwise only if the key frame does not.
   */
  fun requestKeyFrame() {
    handler.post {
      guarded {
        val alreadyAsked = keyWanted
        keyWanted = true
        askForKey()
        val still = SystemClock.uptimeMillis() - lastFrameAt > STILL_AFTER_MS
        if (!alreadyAsked) handler.postDelayed({ guarded { redraw(tries = REDRAW_TRIES) } }, if (still) 0 else KEY_PATIENCE_MS)
      }
    }
  }

  /** Another picture is wanted from now on: the link carries less or more, or the user chose (stage 3.5). Only what must be is made anew. */
  fun wishIs(next: VideoWish) {
    handler.post {
      guarded {
        wish = next
        adapt(screenWidth, screenHeight)
      }
    }
  }

  fun stop() {
    handler.post { close() }
  }

  // ---- on the encoder's thread ----

  private fun adapt(width: Int, height: Int) {
    screenWidth = width
    screenHeight = height
    val next = EncoderPlan.choose(width, height, wish, encoders.map { (codec, info) -> limits(codec, info) }) ?: return fail("no encoder")
    if (next.samePicture(config)) {
      if (next != config) {
        config = next
        codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, next.bitrate) })
        sink.onBitrate(next.bitrate)
      }
      return
    }
    val (oldCodec, oldSurface) = codec to surface
    generation++
    val mine = generation
    val fresh = try {
      open(next, mine, rushed = true)
    } catch (e: Exception) {
      ClipBus.log("encoder: refuses to be rushed, once more without")
      open(next, mine, rushed = false)
    }
    codec = fresh
    val into = fresh.createInputSurface()
    surface = into
    config = next
    sink.onConfig(next)
    fresh.start()
    val showing = virtual
    if (showing == null) {
      virtual = projection.createVirtualDisplay(
        "link-to-mac", next.width, next.height, densityDpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, into, null, handler,
      )
    } else {
      showing.resize(next.width, next.height, densityDpi)
      showing.surface = into
    }
    release(oldCodec, oldSurface)
  }

  /** An encoder that is set up but not started. One that refuses its settings is released here. */
  private fun open(next: EncoderConfig, mine: Int, rushed: Boolean): MediaCodec {
    val fresh = MediaCodec.createByCodecName(encoders.getValue(next.codec).name)
    try {
      fresh.setCallback(
        object : MediaCodec.Callback() {
          override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {}
          override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {}
          override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (mine == generation && !closed) guarded { take(codec, index, info) }
          }
          override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            if (mine == generation && !closed) broke("the encoder stopped")
          }
        },
        handler,
      )
      val format = MediaFormat.createVideoFormat(EncoderPlan.mime(next.codec), next.width, next.height)
      for ((key, value) in EncoderPlan.keys(next, rushed)) {
        when (value) {
          is Float -> format.setFloat(key, value)
          is Long -> format.setLong(key, value)
          else -> format.setInteger(key, value.toInt())
        }
      }
      fresh.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
      return fresh
    } catch (e: Exception) {
      fresh.release()
      throw e
    }
  }

  private fun take(from: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
    val data = from.getOutputBuffer(index)
    val parameterSetsOnly = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0 // they also come with every key frame
    if (data != null && info.size > 0 && !parameterSetsOnly) {
      data.position(info.offset)
      data.limit(info.offset + info.size)
      val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
      if (key) keyWanted = false
      lastFrameAt = SystemClock.uptimeMillis()
      sink.onFrame(data, info.presentationTimeUs, key)
    }
    from.releaseOutputBuffer(index, false)
  }

  private fun askForKey() {
    codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })
  }

  /**
   * Takes the surface away and gives it back a moment later: both within one frame of the system and nothing has changed, so nothing is drawn (seen
   * on the phone: one request in five was never answered). Repeated until the key frame is there.
   */
  private fun redraw(tries: Int) {
    val showing = virtual ?: return
    if (!keyWanted) return
    if (tries == 0) {
      keyWanted = false
      ClipBus.log("encoder: no key frame came")
      return
    }
    showing.surface = null
    handler.postDelayed({
      guarded {
        virtual?.surface = surface
        askForKey()
        handler.postDelayed({ guarded { redraw(tries - 1) } }, KEY_PATIENCE_MS * 2)
      }
    }, SURFACE_AWAY_MS)
  }

  private fun limits(codec: VideoCodec, info: MediaCodecInfo): EncoderLimits {
    val video = info.getCapabilitiesForType(EncoderPlan.mime(codec)).videoCapabilities
    return EncoderLimits(
      codec, video.supportedWidths.upper, video.supportedHeights.upper, video.widthAlignment, video.heightAlignment,
      video.supportedWidths.lower, video.supportedHeights.lower,
    )
  }

  /** Codec calls throw when the system takes the encoder away. Without the projection nothing is left to try. */
  private fun guarded(work: () -> Unit) {
    if (closed) return
    try {
      work()
    } catch (e: SecurityException) {
      fail(e.javaClass.simpleName)
    } catch (e: Exception) {
      broke(e.javaClass.simpleName)
    }
  }

  /** The encoder is gone. Another one in a moment; the virtual display waits without a surface, so the user need not be asked again. */
  private fun broke(what: String) {
    if (closed) return
    val wait = retry.again(SystemClock.uptimeMillis()) ?: return fail(what)
    ClipBus.log("encoder: failed, $what; once more in $wait ms")
    generation++ // nothing of the old one counts any more
    val mine = generation
    virtual?.surface = null
    release(codec, surface)
    codec = null
    surface = null
    config = null
    handler.postDelayed({ if (mine == generation) guarded { adapt(screenWidth, screenHeight) } }, wait)
  }

  /** Debug builds (`QuicSelfTestReceiver`): the encoder is gone, so that the next call to it throws. (`reset()` would not do: it goes silent without a word.) */
  internal fun loseEncoder() {
    handler.post {
      guarded {
        codec?.release()
        askForKey()
      }
    }
  }

  private fun fail(what: String) {
    if (closed) return
    ClipBus.log("encoder: failed, $what")
    close()
    onFailed()
  }

  private fun close() {
    if (closed) return
    closed = true
    virtual?.release()
    virtual = null
    release(codec, surface)
    codec = null
    surface = null
    ClipBus.log("encoder: stopped")
    thread.quitSafely()
  }

  private fun release(codec: MediaCodec?, surface: Surface?) {
    try {
      codec?.stop()
    } catch (e: Exception) {
      // It may have failed already; releasing it is what counts.
    }
    codec?.release()
    surface?.release()
  }

  private companion object {
    /** A moving screen delivers the key frame well within this (a frame every 17 ms, 34 ms to encode a key frame). */
    const val KEY_PATIENCE_MS = 60L

    /** Longer than the 100 ms at which a screen that just stopped repeats its last frame. */
    const val STILL_AFTER_MS = 150L

    /** A little more than one frame at 60 a second. */
    const val SURFACE_AWAY_MS = 20L
    const val REDRAW_TRIES = 5
  }
}
