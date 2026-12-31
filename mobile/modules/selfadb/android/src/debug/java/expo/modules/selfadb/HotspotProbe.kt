package expo.modules.selfadb

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Debug builds only (plan stage 2b.1): what an ordinary app can see of the phone's own hotspot. Logs kinds, counts and times, never an address or
 * an interface name.
 */
object HotspotProbe {
  private var callback: ConnectivityManager.NetworkCallback? = null

  /** One line per interface that is up: whose it is and how big its IPv4 network is. */
  fun interfaces(context: Context) {
    val cm = context.getSystemService(ConnectivityManager::class.java)
    val owners = HashMap<String, String>()
    @Suppress("DEPRECATION")
    for (n in cm.allNetworks) {
      val iface = cm.getLinkProperties(n)?.interfaceName ?: continue
      val caps = cm.getNetworkCapabilities(n)
      owners[iface] = when {
        caps == null -> "unknown"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
        else -> "other"
      }
    }
    val all = try { NetworkInterface.getNetworkInterfaces()?.toList().orEmpty() } catch (e: Exception) {
      ClipBus.log("hotspot-probe: interfaces failed (${e.javaClass.simpleName})")
      return
    }
    var i = 0
    for (nif in all) {
      if (!nif.isUp) continue
      val v4 = nif.interfaceAddresses.filter { it.address is Inet4Address }
      if (v4.isEmpty()) continue
      val kind = owners[nif.name] ?: "no network"
      val prefix = v4.first().networkPrefixLength
      val private = v4.first().address.isSiteLocalAddress
      ClipBus.log("hotspot-probe: interface ${i++}: $kind, loopback=${nif.isLoopback}, p2p=${nif.isPointToPoint}, prefix=$prefix, private=$private")
    }
    ClipBus.log("hotspot-probe: $i interface(s) with IPv4, ${owners.size} network(s)")
  }

  /** Whether the rule of stage 2b.2 calls the Mac's address (from adb, for this test only) reachable. */
  fun reach(context: Context, mac: String) {
    val found = LocalInterfaces.read(context)
    ClipBus.log("hotspot-probe: ${found.size} interface(s), ${found.count { it.carrierOrVpn }} carrier or vpn, the Mac is reachable=${LocalReach.reachable(mac, found)}")
  }

  /** Listens for the phone's own hotspot the documented way (Android 15 and later), the news stage 2b.4 is built on. */
  fun listen(context: Context) {
    if (callback != null || Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM) return
    val cb = object : ConnectivityManager.NetworkCallback() {
      override fun onAvailable(network: Network) { ClipBus.log("hotspot-probe: a local network appeared") }
      override fun onLost(network: Network) { ClipBus.log("hotspot-probe: a local network went") }
    }
    val request = NetworkRequest.Builder().clearCapabilities().addCapability(NetworkCapabilities.NET_CAPABILITY_LOCAL_NETWORK)
      .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build()
    context.applicationContext.getSystemService(ConnectivityManager::class.java).registerNetworkCallback(request, cb)
    callback = cb
    ClipBus.log("hotspot-probe: listening for local networks")
  }
}
