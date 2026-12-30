package expo.modules.selfadb.quic

/**
 * A Mac that goes to sleep says no goodbye (plan stage 2.11): the QUIC stream breaks after 30 s, but the LAN socket only notices with its own
 * 60 s ping, so for a minute or two the transport rule still says "LAN" while nobody is there. A file only QUIC can carry must not fail in that
 * window. So after two failed attempts the sender doubts the link: it reconnects the LAN socket ([awaitAnswer] waits for a fresh
 * authentication) and asks [mayWait].
 *
 *  - No answer: the Mac is away. The file waits for the LAN, however often that happens (a long sleep must never fail a file).
 *  - An answer: the Mac is awake and QUIC itself is the problem. The file waits too, which means it is tried again at once, but only until it
 *    has come back here [MAX_STRIKES] times in a row without [MIN_PROGRESS] new bytes; then it fails, or it would go round for ever.
 *
 * Pure and not thread-safe: one sender thread owns it. The Mac's twin is `LanDoubt` in `Quic/LanDoubt.swift`; change both together.
 */
class LanDoubt {
  private class Seen(var best: Long, var strikes: Int)

  private val seen = HashMap<String, Seen>()

  /** [reached]: how far into the file the last attempts got. False = give up on it. */
  fun mayWait(id: String, reached: Long, answered: Boolean): Boolean {
    if (!answered) {
      seen.remove(id)
      return true
    }
    val before = seen[id]
    if (before == null || reached >= before.best + MIN_PROGRESS) {
      seen[id] = Seen(reached, 1)
      return true
    }
    before.strikes++
    if (before.strikes < MAX_STRIKES) return true
    seen.remove(id)
    return false
  }

  companion object {
    const val MAX_STRIKES = 3
    const val MIN_PROGRESS = 1L shl 20
    const val ANSWER_TIMEOUT_MS = 10_000L
    const val ANSWER_INTERVAL_MS = 200L

    /** Waits until [joins] (a count of LAN authentications) has moved past [before]: true = the other side answered in time. */
    fun awaitAnswer(
      before: Int,
      joins: () -> Int,
      isCancelled: () -> Boolean,
      timeoutMs: Long = ANSWER_TIMEOUT_MS,
      intervalMs: Long = ANSWER_INTERVAL_MS,
      sleep: (Long) -> Unit = { Thread.sleep(it) },
      clockMs: () -> Long = { System.nanoTime() / 1_000_000 },
    ): Boolean {
      val deadline = clockMs() + timeoutMs
      while (true) {
        if (joins() != before) return true
        if (isCancelled() || clockMs() >= deadline) return false
        sleep(intervalMs)
      }
    }
  }
}
