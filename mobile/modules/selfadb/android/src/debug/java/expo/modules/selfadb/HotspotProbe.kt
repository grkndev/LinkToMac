package expo.modules.selfadb

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import androidx.core.content.ContextCompat
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * Debug builds only (plan stage 2b.1): what an ordinary app can see of the phone's own hotspot. Logs kinds, counts and times, never an address or
 * an interface name.
 */
object HotspotProbe {
  private var receiver: BroadcastReceiver? = null
  @Volatile private var watching = false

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

  /** Listens for the undocumented access point broadcast; a sticky one arrives at once. */
  fun listen(context: Context) {
    if (receiver != null) return
    val r = object : BroadcastReceiver() {
      override fun onReceive(c: Context, intent: Intent) {
        ClipBus.log("hotspot-probe: ap state ${intent.getIntExtra("wifi_state", -1)}, sticky=$isInitialStickyBroadcast")
      }
    }
    receiver = r
    val sticky = ContextCompat.registerReceiver(
      context.applicationContext, r, IntentFilter("android.net.wifi.WIFI_AP_STATE_CHANGED"), ContextCompat.RECEIVER_EXPORTED,
    )
    ClipBus.log("hotspot-probe: listening, sticky intent=${sticky != null}")
  }

  /** Logs every change of "there is a private, non-cellular interface", twice a second for [seconds]. */
  fun watch(seconds: Int) {
    if (watching) return
    watching = true
    Thread {
      var last: Int? = null
      val end = SystemClock.elapsedRealtime() + seconds * 1000L
      while (SystemClock.elapsedRealtime() < end) {
        val n = try {
          NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().count { nif ->
            nif.isUp && !nif.isLoopback && !nif.isPointToPoint &&
              nif.interfaceAddresses.any { it.address is Inet4Address && it.address.isSiteLocalAddress && it.networkPrefixLength in 16..28 }
          }
        } catch (e: Exception) { -1 }
        if (n != last) { ClipBus.log("hotspot-probe: local interfaces now $n"); last = n }
        Thread.sleep(500)
      }
      watching = false
      ClipBus.log("hotspot-probe: watch ended")
    }.start()
  }
}
