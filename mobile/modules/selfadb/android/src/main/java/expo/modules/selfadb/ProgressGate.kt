package expo.modules.selfadb

/**
 * Holds progress events for the Files screen back to at most four in any second (stage 2.9). One gate serves a whole batch: with one per file a
 * folder of small files sent an event for each of them, however quickly they followed each other. Only progress asks the gate; a change of
 * status (`done`, `failed`, …) is always sent.
 */
class ProgressGate(private val intervalMs: Long = INTERVAL_MS, private val now: () -> Long) {
  private var last: Long? = null

  /** True when a progress event may go out now (and counts it). */
  fun pass(): Boolean {
    val at = now()
    last?.let { if (at - it < intervalMs) return false }
    last = at
    return true
  }

  companion object {
    const val INTERVAL_MS = 300L
  }
}
