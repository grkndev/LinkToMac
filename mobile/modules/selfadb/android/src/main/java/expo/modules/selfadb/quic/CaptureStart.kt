package expo.modules.selfadb.quic

/**
 * May a screen capture start? Pure, asked before [CaptureService] is touched: Android refuses a `mediaProjection` service
 * without the user's consent, and the consent is good for one session only.
 */
object CaptureStart {
  enum class Verdict { Start, NoConsent, Busy }

  /** `Activity.RESULT_OK`, spelled out so that this file needs no Android. */
  const val RESULT_OK = -1

  /** A running capture comes first: whatever the new request carries, it must not disturb the one the user agreed to. */
  fun decide(resultCode: Int, hasData: Boolean, running: Boolean): Verdict = when {
    running -> Verdict.Busy
    resultCode != RESULT_OK || !hasData -> Verdict.NoConsent
    else -> Verdict.Start
  }
}
