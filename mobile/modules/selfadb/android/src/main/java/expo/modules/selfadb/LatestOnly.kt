package expo.modules.selfadb

/**
 * Runs what is submitted at most once per [intervalMs], and always runs the LAST one (stage 2.9). For a notification that counts things: Android
 * drops updates that come too fast without saying so, and the dropped one is the final count. The first submission runs at once on the caller's
 * thread; what comes too early waits (only the newest is kept) and runs through [schedule].
 */
class LatestOnly(
  private val intervalMs: Long = 1_000L,
  private val now: () -> Long,
  private val schedule: (delayMs: Long, run: () -> Unit) -> Unit,
) {
  private var lastRun: Long? = null
  private var waiting: (() -> Unit)? = null

  fun submit(action: () -> Unit) {
    val delay: Long
    synchronized(this) {
      val at = now()
      val left = lastRun?.let { it + intervalMs - at } ?: 0L
      if (waiting != null) {
        waiting = action // a run is on its way and takes this one along
        return
      }
      if (left <= 0) lastRun = at else waiting = action
      delay = left
    }
    if (delay <= 0) action() else schedule(delay, ::runWaiting)
  }

  private fun runWaiting() {
    val action = synchronized(this) {
      lastRun = now()
      waiting.also { waiting = null }
    }
    action?.invoke()
  }
}
