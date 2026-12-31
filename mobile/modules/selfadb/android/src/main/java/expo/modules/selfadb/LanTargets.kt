package expo.modules.selfadb

/**
 * Which Mac address the LAN client should be on right now (plan stage 2b.3): the address book plus the question whether an address can be dialled at
 * all. As a Wi-Fi client the phone dials whatever the book prefers, as it always did (a campus network may route between ranges). Without Wi-Fi only
 * an address on a network of the phone's own counts ([LocalReach]: its Mobile Hotspot). Anything else would go out over mobile data, where the
 * operator's network may use the very same private range.
 *
 * Pure: the reachability is a parameter. [ConnectionManager] owns one and calls it on its own thread. Never prints an address.
 */
internal class LanTargets(private val book: LanHostBook, private val reachable: (String) -> Boolean) {
  data class Target(val host: String, val port: Int) {
    override fun toString() = "Target"
  }

  sealed class Decision {
    /** Leave the client as it is (which may be: there is none). */
    object Keep : Decision() { override fun toString() = "Keep" }

    /** Dial this address; a client on another one is replaced. */
    data class Dial(val target: Target) : Decision()

    /** The client's address cannot be reached any more and there is no other: stop dialling. */
    object Stop : Decision() { override fun toString() = "Stop" }
  }

  /** The phone is a Wi-Fi client of at least one network. */
  var onWifi = false

  /** The phone runs a network of its own, its Mobile Hotspot ([LocalReach.ownNetwork], stage 2b.4). Only kept up to date while there is no Wi-Fi. */
  var onHotspot = false

  /** Whether mDNS should look for the Mac: on a network it can be on, and only until there is a link ([linked]). */
  fun wantsDiscovery(linked: Boolean): Boolean = !linked && (onWifi || onHotspot)

  fun mayDial(host: String): Boolean = onWifi || reachable(host)

  /**
   * [current]: the address the client is on, joined or still trying; null when there is no client. An address on a network the phone is on right now goes
   * first, however well another one worked before: back home from the hotspot, the hotspot's address is the one that joined last.
   */
  fun decide(current: Target?): Decision {
    val best = (book.best(reachable) ?: book.best(::mayDial))?.let { Target(it.host, it.port) }
    return when {
      best != null && best != current -> Decision.Dial(best)
      best == null && current != null && !mayDial(current.host) -> Decision.Stop
      else -> Decision.Keep
    }
  }
}
