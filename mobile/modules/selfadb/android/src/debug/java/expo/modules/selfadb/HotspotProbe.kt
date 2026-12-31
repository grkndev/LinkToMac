package expo.modules.selfadb

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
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

  /** Looks for the Mac by mDNS without the multicast lock, and says how long it took. */
  fun find(context: Context) {
    val room = context.getSharedPreferences("linktomac_relay", Context.MODE_PRIVATE).all.entries.firstOrNull { it.key == "room" }?.value as? String
    if (room == null) { ClipBus.log("hotspot-probe: no pairing"); return }
    val began = SystemClock.elapsedRealtime()
    var seen = false
    val d = LanDiscovery(context.applicationContext, room, multicast = false, log = { ClipBus.log(it) }, onFound = { host, _ ->
      if (!seen) ClipBus.log("hotspot-probe: found without the lock after ${SystemClock.elapsedRealtime() - began} ms, reachable=${LocalReach.reachable(host, LocalInterfaces.read(context))}") // log-privacy: ok, a yes or no
      seen = true
    })
    d.start()
    Handler(Looper.getMainLooper()).postDelayed({ d.stop(); if (!seen) ClipBus.log("hotspot-probe: not found without the lock in 20 s") }, 20_000)
  }

  /** What one look at the phone's own networks costs. */
  fun cost(context: Context) = Thread {
    val n = 200
    val wall = System.nanoTime(); val cpu = SystemClock.currentThreadTimeMillis()
    repeat(n) { LocalInterfaces.read(context) }
    ClipBus.log("hotspot-probe: one look takes ${(System.nanoTime() - wall) / n / 1000} us, ${(SystemClock.currentThreadTimeMillis() - cpu) * 1000 / n} us of CPU")
  }.start()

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
