package expo.modules.selfadb.quic

import expo.modules.selfadb.HistoryEntry

/**
 * The files that wait for the LAN (plan stage 2.8): too big for the WebSocket path, so when the link falls to the relay they pause instead of
 * failing, and go on by themselves once QUIC is possible again. The Files history IS the list (a row with status [HistoryEntry.WAIT_FOR_LAN]), so
 * a wait survives a service restart; [held] only adds the send item of a file that cannot be rebuilt from its row (no persisted read grant).
 *
 * Every row changes status inside this class's lock, so a file is taken by exactly one resume and a wait that was given up is never sent.
 * Pure: the history and the way to rebuild an item are parameters.
 */
class LanWait<T : Any>(
  private val rows: () -> List<HistoryEntry>,
  private val record: (HistoryEntry) -> Unit,
  private val rebuild: (HistoryEntry) -> T?,
) {
  private val held = HashMap<String, T>()

  /** The file behind [row] pauses. */
  @Synchronized
  fun park(row: HistoryEntry, item: T) {
    held[row.id] = item
    record(row.copy(status = HistoryEntry.WAIT_FOR_LAN, error = null))
  }

  @Synchronized
  fun anyHeld(match: (T) -> Boolean): Boolean = held.values.any(match)

  /**
   * Everything that waits, oldest first, when [ready] (the transport rule says QUIC); nothing otherwise. The rows become `queued`. A row whose file
   * cannot be reached any more is marked as the interrupted send it is.
   */
  @Synchronized
  fun take(ready: Boolean): List<Pair<HistoryEntry, T>> {
    if (!ready) return emptyList()
    return rows().filter { it.status == HistoryEntry.WAIT_FOR_LAN }.asReversed().mapNotNull { row ->
      val item = held.remove(row.id) ?: rebuild(row)
      if (item == null) {
        record(row.copy(status = "failed", error = "Interrupted"))
        null
      } else {
        val queued = row.copy(status = "queued")
        record(queued)
        queued to item
      }
    }
  }

  /** The user gave up waiting. Returns the held item, if any, so its staged copy can be deleted. */
  @Synchronized
  fun cancel(id: String): T? {
    val row = rows().firstOrNull { it.id == id && it.status == HistoryEntry.WAIT_FOR_LAN } ?: return null
    record(row.copy(status = "cancelled"))
    return held.remove(id)
  }
}
