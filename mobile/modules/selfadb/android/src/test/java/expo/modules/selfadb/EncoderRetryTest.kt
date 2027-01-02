package expo.modules.selfadb

import expo.modules.selfadb.quic.EncoderRetry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/** Stage 3.7: an encoder that fails is set up anew, but not for ever. */
class EncoderRetryTest {
  @Test fun threeTimesAndThenNoMore() {
    val retry = EncoderRetry()
    assertEquals(listOf(100L, 500L, 1_000L, null, null), List(5) { retry.again(1_000L + it * 2_000) })
  }

  @Test fun failuresFarApartNeverAddUp() {
    val retry = EncoderRetry()
    repeat(50) { assertEquals(100L, retry.again(it * EncoderRetry.WITHIN_MS)) }
  }

  @Test fun theCountGoesDownAsTheOldOnesPass() {
    val retry = EncoderRetry()
    for (at in listOf(0L, 10_000L, 20_000L)) assertNotNull(retry.again(at))
    assertNull(retry.again(29_999))
    assertEquals("the first one is thirty seconds ago", 1_000L, retry.again(30_000))
    assertNull(retry.again(39_999))
    assertNotNull(retry.again(40_000))
  }
}
