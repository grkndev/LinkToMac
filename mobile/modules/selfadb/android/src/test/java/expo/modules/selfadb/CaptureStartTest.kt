package expo.modules.selfadb

import android.app.Activity
import expo.modules.selfadb.quic.CaptureStart
import expo.modules.selfadb.quic.CaptureStart.Verdict
import org.junit.Assert.assertEquals
import org.junit.Test

class CaptureStartTest {
  private val ok = CaptureStart.RESULT_OK

  @Test fun theConstantIsAndroids() = assertEquals(Activity.RESULT_OK, CaptureStart.RESULT_OK)

  @Test fun consentWithItsDataStarts() = assertEquals(Verdict.Start, CaptureStart.decide(ok, hasData = true, running = false))

  @Test fun theUserSaidNo() = assertEquals(Verdict.NoConsent, CaptureStart.decide(Activity.RESULT_CANCELED, hasData = false, running = false))

  /** Each half alone is not a consent: a code without data cannot open a projection, and data with a refusal must not. */
  @Test fun halfAConsentIsNone() {
    assertEquals(Verdict.NoConsent, CaptureStart.decide(ok, hasData = false, running = false))
    assertEquals(Verdict.NoConsent, CaptureStart.decide(Activity.RESULT_CANCELED, hasData = true, running = false))
  }

  @Test fun aRunningCaptureIsNeverDisturbed() {
    for (code in listOf(ok, Activity.RESULT_CANCELED)) for (data in listOf(true, false)) {
      assertEquals(Verdict.Busy, CaptureStart.decide(code, data, running = true))
    }
  }
}
