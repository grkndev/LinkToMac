package expo.modules.selfadb.quic

import java.nio.ByteBuffer

/**
 * The encoder's frames on their way to the Mac (stage 3.4). A key frame takes its picture's size and codec along, so the Mac needs no other word when
 * the phone is turned. [also] sees everything too (the measurements of debug builds).
 */
class VideoSender(private val send: (data: ByteBuffer, ptsUs: Long, config: EncoderConfig?) -> Boolean, private val also: FrameSink? = null) : FrameSink {
  private var config: EncoderConfig? = null

  override fun onConfig(config: EncoderConfig) {
    this.config = config
    also?.onConfig(config)
  }

  override fun onBitrate(bitrate: Int) {
    also?.onBitrate(bitrate)
  }

  override fun onFrame(data: ByteBuffer, ptsUs: Long, key: Boolean) {
    also?.onFrame(data, ptsUs, key)
    val now = config ?: return
    send(data, ptsUs, if (key) now else null)
  }
}
