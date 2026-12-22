package expo.modules.selfadb.quic

/**
 * What a sender does when a QUIC stream broke part way through a file (plan stage 2.7): the phone keeps what it got, so the question is only
 * which path the file takes NOW. The transport rule is asked again ([FileTransportChoice]) every [intervalMs] for at most [timeoutMs], because
 * the link state that decides it (the LAN link going away, the relay taking over) arrives a little after the stream breaks. Pure: the clock and
 * the sleep are parameters, so a test does not wait.
 */
object QuicFallback {
  enum class Settled {
    /** The link is on the relay now: the file continues over the WebSocket path, from the receiver's `have`. */
    WS,

    /** Still looks like the LAN when the time ran out: one more QUIC attempt, then give up. */
    QUIC,

    /** Too big for the WebSocket path and no LAN: the file pauses and goes on when the LAN is back (stage 2.8, [LanWait]). */
    WAIT_FOR_LAN,
    TOO_LARGE,
    CANCELLED,
  }

  const val SETTLE_TIMEOUT_MS = 20_000L
  const val SETTLE_INTERVAL_MS = 500L

  fun settle(
    choose: () -> FileTransportChoice,
    isCancelled: () -> Boolean,
    timeoutMs: Long = SETTLE_TIMEOUT_MS,
    intervalMs: Long = SETTLE_INTERVAL_MS,
    sleep: (Long) -> Unit = { Thread.sleep(it) },
    clockMs: () -> Long = { System.nanoTime() / 1_000_000 },
  ): Settled {
    val deadline = clockMs() + timeoutMs
    while (true) {
      if (isCancelled()) return Settled.CANCELLED
      when (choose()) {
        FileTransportChoice.WS -> return Settled.WS
        FileTransportChoice.WAIT_FOR_LAN -> return Settled.WAIT_FOR_LAN
        FileTransportChoice.TOO_LARGE -> return Settled.TOO_LARGE
        FileTransportChoice.QUIC -> Unit
      }
      if (clockMs() >= deadline) return Settled.QUIC
      sleep(intervalMs)
    }
  }
}
