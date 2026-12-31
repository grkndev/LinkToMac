package expo.modules.selfadb

/**
 * Is an address on a network this phone is itself part of (plan stage 2b.2)? That is the question behind the direct link on the phone's own Mobile
 * Hotspot: the phone is no Wi-Fi client there, Android reports no Wi-Fi network for it and never announces the hotspot to an app, but the Mac's
 * address lies inside the network of one of the phone's own interfaces.
 *
 * **Carrier networks are left out on purpose.** Carriers hand out private addresses too (both cellular interfaces of the test phone had one), so
 * without that the Mac's private address could be looked for inside the operator's network.
 *
 * Pure: the interfaces come in as plain values ([LocalInterfaces] reads them). Nothing here prints an address or an interface name.
 */
internal object LocalReach {
  /** A smaller prefix than this is no local network but a routed range; a larger one than [MAX_PREFIX] has no room for a second device. */
  const val MIN_PREFIX = 16
  const val MAX_PREFIX = 30

  /** One IPv4 address of an interface, with the size of its network. */
  class Address(val ip: String, val prefix: Int)

  class Interface(
    val up: Boolean,
    val loopback: Boolean,
    val pointToPoint: Boolean,
    /** It belongs to a cellular or a VPN network. */
    val carrierOrVpn: Boolean,
    /** It belongs to a network the phone has joined for internet access (a Wi-Fi), as opposed to one the phone runs itself. */
    val joined: Boolean,
    val addresses: List<Address>,
  ) {
    override fun toString() = "Interface(up=$up, carrierOrVpn=$carrierOrVpn, ${addresses.size} address(es))"
  }

  /** True when the phone runs a network of its own: its hotspot is on. */
  fun ownNetwork(interfaces: List<Interface>): Boolean =
    interfaces.any { nif -> isLocal(nif) && !nif.joined && nif.addresses.any { it.prefix in MIN_PREFIX..MAX_PREFIX && privateIpv4(it.ip) != null } }

  private fun isLocal(nif: Interface): Boolean = nif.up && !nif.loopback && !nif.pointToPoint && !nif.carrierOrVpn

  /** True when [host] is another device's private IPv4 inside the network of one of [interfaces]. */
  fun reachable(host: String, interfaces: List<Interface>): Boolean {
    val target = privateIpv4(host) ?: return false
    val local = interfaces.filter(::isLocal).flatMap { it.addresses }
    // The phone's own address on any of them is the phone, whatever network it is seen through.
    if (local.any { privateIpv4(it.ip) == target }) return false
    return local.any { contains(it, target) }
  }

  private fun contains(own: Address, target: Int): Boolean {
    if (own.prefix !in MIN_PREFIX..MAX_PREFIX) return false
    val ip = privateIpv4(own.ip) ?: return false
    val mask = -1 shl (32 - own.prefix)
    if (ip and mask != target and mask) return false
    val hostPart = target and mask.inv()
    return hostPart != 0 && hostPart != mask.inv() // neither the network's own address nor its broadcast address
  }

  private fun privateIpv4(ip: String): Int? =
    if (StatLan.isPrivateIpv4(ip)) ip.split('.').fold(0) { acc, part -> (acc shl 8) or part.toInt() } else null
}
