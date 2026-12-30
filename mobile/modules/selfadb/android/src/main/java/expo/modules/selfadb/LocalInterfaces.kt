package expo.modules.selfadb

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Reads the phone's network interfaces for [LocalReach]. Any failure is an empty list, which means "nothing is reachable": the app then behaves as it
 * did before there was a direct link on the hotspot. Never logs an address or an interface name.
 */
internal object LocalInterfaces {
  fun read(context: Context): List<LocalReach.Interface> = try {
    val carriers = carrierInterfaces(context.getSystemService(ConnectivityManager::class.java))
    NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().map { nif ->
      LocalReach.Interface(
        up = nif.isUp,
        loopback = nif.isLoopback,
        pointToPoint = nif.isPointToPoint,
        carrierOrVpn = nif.name in carriers,
        addresses = nif.interfaceAddresses.mapNotNull { a ->
          (a.address as? Inet4Address)?.hostAddress?.let { LocalReach.Address(it, a.networkPrefixLength.toInt()) }
        },
      )
    }
  } catch (e: Exception) {
    emptyList()
  }

  /** The names of the interfaces that carry a cellular or a VPN network. */
  @Suppress("DEPRECATION") // allNetworks: a snapshot is exactly what is wanted here, a callback would have to be kept for it
  private fun carrierInterfaces(cm: ConnectivityManager): Set<String> = cm.allNetworks.mapNotNull { n ->
    val caps = cm.getNetworkCapabilities(n) ?: return@mapNotNull null
    val carrier = caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) || caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
    if (carrier) cm.getLinkProperties(n)?.interfaceName else null
  }.toSet()
}
