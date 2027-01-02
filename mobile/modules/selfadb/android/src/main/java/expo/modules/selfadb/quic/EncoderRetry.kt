package expo.modules.selfadb.quic

/**
 * How often an encoder that failed is set up anew (stage 3.7). Another app may take the hardware for a moment, and that is no reason to ask the user
 * for the screen again. One that fails time after time is broken, and then the sharing ends. Pure.
 */
class EncoderRetry {
  private val failures = ArrayDeque<Long>()

  /** It failed. In how many ms to try again; null: too often, give up. */
  fun again(nowMs: Long): Long? {
    while (failures.isNotEmpty() && nowMs - failures.first() >= WITHIN_MS) failures.removeFirst()
    if (failures.size >= MOST) return null
    failures.addLast(nowMs)
    return WAITS_MS[failures.size - 1]
  }

  companion object {
    const val MOST = 3
    const val WITHIN_MS = 30_000L

    /** Longer each time: whoever took the encoder may need a moment to give it back. */
    private val WAITS_MS = longArrayOf(100, 500, 1_000)
  }
}
