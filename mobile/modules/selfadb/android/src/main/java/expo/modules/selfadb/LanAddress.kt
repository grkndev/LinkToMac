package expo.modules.selfadb

import java.net.Inet4Address
import java.net.InetAddress

/**
 * Which addresses the LAN client can dial, and how one is written into a URL. Pure, JVM-testable; never logs an address.
 *
 * Why it exists: on a network that hands out IPv6, mDNS can resolve the Mac to an IPv6 address. Written into `ws://host:port` as it is, that is
 * not a URL: OkHttp throws, and the client that threw never tried again (stage 2.11). The rest of the app (the address book, the QUIC client) keeps
 * the address raw; only the URL needs the brackets.
 */
internal object LanAddress {
  /** A link-local address carries its interface as a zone (`fe80::1%wlan0`), which a URL cannot express: there is no way to dial it. */
  fun isDialable(host: String): Boolean = host.isNotBlank() && '%' !in host

  fun wsUrl(host: String, port: Int): String = "ws://${if (':' in host) "[$host]" else host}:$port/ws"

  /** The address to use of the ones a service resolved to: IPv4 first (the Mac's own hint is IPv4 too), else the first dialable one, else null. */
  fun pick(addresses: List<InetAddress>): String? =
    (addresses.firstOrNull { it is Inet4Address } ?: addresses.firstOrNull { !it.isLinkLocalAddress && isDialable(it.hostAddress ?: "") })?.hostAddress
}
