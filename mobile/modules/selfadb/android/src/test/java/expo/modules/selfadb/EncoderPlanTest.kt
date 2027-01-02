package expo.modules.selfadb

import android.media.MediaFormat
import expo.modules.selfadb.quic.EncoderConfig
import expo.modules.selfadb.quic.EncoderLimits
import expo.modules.selfadb.quic.EncoderPlan
import expo.modules.selfadb.quic.VideoCodec
import expo.modules.selfadb.quic.VideoWish
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class EncoderPlanTest {
  private val avc = EncoderLimits(VideoCodec.H264, 8192, 8192)
  private val hevc = EncoderLimits(VideoCodec.HEVC, 8192, 8192)
  private val both = listOf(avc, hevc)

  private fun size(w: Int, h: Int, wish: VideoWish = VideoWish(), encoders: List<EncoderLimits> = both): Pair<Int, Int> =
    EncoderPlan.choose(w, h, wish, encoders)!!.let { it.width to it.height }

  @Test fun thePhoneOfTheMeasurements() {
    assertEquals(EncoderConfig(VideoCodec.H264, 1080, 2340, 60, 12_000_000), EncoderPlan.choose(1440, 3120, VideoWish(), both))
  }

  @Test fun theShortSideIsWhatCountsWhicheverWayThePhoneIsHeld() {
    assertEquals(1080 to 2340, size(1440, 3120))
    assertEquals(2340 to 1080, size(3120, 1440))
    assertEquals(720 to 1560, size(1440, 3120, VideoWish(maxRes = 720)))
  }

  @Test fun aSmallScreenIsNeverEnlarged() {
    assertEquals(720 to 1280, size(720, 1280))
    assertEquals(1440 to 3120, size(1440, 3120, VideoWish(maxRes = 4320)))
  }

  @Test fun aSharedAppsWindowKeepsItsOwnShape() {
    assertEquals("half of a split screen", 1080 to 1138, size(1440, 1518))
    assertEquals("the smaller part, wider than high: never enlarged", 1440 to 842, size(1440, 842))
    assertEquals("a pop-up window", 720 to 1180, size(720, 1180))
  }

  @Test fun aWindowTooSmallForTheEncoderIsEnlargedInItsShape() {
    val picky = listOf(EncoderLimits(VideoCodec.H264, 4096, 4096, minWidth = 256, minHeight = 256))
    assertEquals(256 to 512, size(100, 200, encoders = picky))
    assertEquals(512 to 256, size(200, 100, encoders = picky))
    assertEquals("nothing to do", 300 to 400, size(300, 400, encoders = picky))
    assertEquals("the least counts after the wish too", 256 to 4096, size(100, 4000, VideoWish(maxRes = 240), picky))
  }

  @Test fun sidesAreEvenAndOnTheEncodersSteps() {
    assertEquals(1080 to 2398, size(1081, 2401))
    assertEquals(1080 to 2400, size(1080, 2400))
    assertEquals(1072 to 2336, size(1440, 3120, encoders = listOf(avc.copy(widthStep = 16, heightStep = 16))))
    val (w, h) = size(1079, 2339, encoders = listOf(avc.copy(widthStep = 1, heightStep = 1)))
    assertTrue("$w x $h", w % 2 == 0 && h % 2 == 0 && w <= 1079 && h <= 2339)
  }

  @Test fun anEncoderThatCannotDoTheSizeGetsASmallerOneOfTheSameShape() {
    assertEquals(886 to 1920, size(1440, 3120, encoders = listOf(avc.copy(maxWidth = 1920, maxHeight = 1920))))
  }

  @Test fun theFirstWishedCodecThatIsThereWinsAndH264StandsIn() {
    fun codec(wish: List<VideoCodec>, encoders: List<EncoderLimits>) = EncoderPlan.choose(1440, 3120, VideoWish(codecs = wish), encoders)?.codec
    assertEquals(VideoCodec.HEVC, codec(listOf(VideoCodec.HEVC, VideoCodec.H264), both))
    assertEquals(VideoCodec.H264, codec(listOf(VideoCodec.H264, VideoCodec.HEVC), both))
    assertEquals(VideoCodec.H264, codec(listOf(VideoCodec.HEVC), listOf(avc)))
    assertNull(codec(listOf(VideoCodec.H264), emptyList()))
    assertNull("HEVC was not asked for", codec(listOf(VideoCodec.H264), listOf(hevc)))
  }

  @Test fun noSizeNoConfig() = assertNull(EncoderPlan.choose(0, 3120, VideoWish(), both))

  @Test fun theBitrateFollowsThePictureAndStaysInBounds() {
    fun bitrate(wish: VideoWish) = EncoderPlan.choose(1440, 3120, wish, both)!!.bitrate
    assertEquals(6_000_000, bitrate(VideoWish(fps = 30)))
    assertEquals(20_000_000, bitrate(VideoWish(maxRes = 4320, fps = 120)))
    assertEquals(300_000, bitrate(VideoWish(maxRes = 240, fps = 1)))
    assertEquals("what the link carries (stage 3.5)", 1_600_000, bitrate(VideoWish(maxRes = 720, fps = 30, maxKbps = 1600)))
    val small = EncoderPlan.choose(720, 1280, VideoWish(maxKbps = 9000), both)!!
    assertEquals("a screen smaller than asked for needs less", 4_000_000, small.bitrate)
  }

  /** What decides whether a running encoder is replaced: the same picture is the same config, a turned phone is another one. */
  @Test fun turningThePhoneIsANewConfigAndBackIsTheOldOne() {
    val upright = EncoderPlan.choose(1440, 3120, VideoWish(), both)
    assertEquals(upright, EncoderPlan.choose(1440, 3120, VideoWish(), both))
    assertNotEquals(upright, EncoderPlan.choose(3120, 1440, VideoWish(), both))
  }

  /** The link carries less: the running encoder takes another bitrate, a smaller picture or fewer frames need another one. */
  @Test fun onlyABitrateIsTakenByTheRunningEncoder() {
    val full = EncoderPlan.choose(1440, 3120, VideoWish(), both)!!
    assertTrue(EncoderPlan.choose(1440, 3120, VideoWish(maxKbps = 6000), both)!!.samePicture(full))
    assertFalse(EncoderPlan.choose(1440, 3120, VideoWish(fps = 30), both)!!.samePicture(full))
    assertFalse(EncoderPlan.choose(1440, 3120, VideoWish(maxRes = 720), both)!!.samePicture(full))
    assertFalse(full.samePicture(null))
  }

  @Test fun theKeysThatPhaseZeroPaidFor() {
    val keys = EncoderPlan.keys(EncoderConfig(VideoCodec.H264, 1080, 2340, 60, 12_000_000))
    assertEquals("a float, or 120 frames a second get in; above 60, or a 60 Hz panel loses frames", 62f, keys[MediaFormat.KEY_MAX_FPS_TO_ENCODER])
    assertEquals("as fast as it can", 32_767, keys[MediaFormat.KEY_OPERATING_RATE])
    val calm = EncoderPlan.keys(EncoderConfig(VideoCodec.H264, 1080, 2340, 60, 12_000_000), rushed = false)
    assertEquals("for an encoder that refuses: everything but that", keys - MediaFormat.KEY_OPERATING_RATE, calm)
    assertEquals("a long", 100_000L, keys[MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER])
    assertEquals(0, keys[MediaFormat.KEY_MAX_B_FRAMES])
    assertEquals(1, keys[MediaFormat.KEY_PREPEND_HEADER_TO_SYNC_FRAMES])
    assertEquals(12_000_000, keys[MediaFormat.KEY_BIT_RATE])
    assertNotEquals(keys[MediaFormat.KEY_PROFILE], EncoderPlan.keys(EncoderConfig(VideoCodec.HEVC, 1080, 2340, 60, 1))[MediaFormat.KEY_PROFILE])
  }
}
