package expo.modules.selfadb

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.net.InetAddress
import java.security.MessageDigest
import java.util.ArrayDeque

/**
 * Finds the paired Mac's [LanServer] on the local network via mDNS (`_linktomac._tcp`). The Mac
 * advertises a TXT `rid` derived from the pairing room; we recompute the same `rid` and only report
 * a service whose `rid` matches — so on a multi-Mac LAN we connect to the *right* Mac.
 *
 * This is the "auto-heal" half of the hybrid discovery: a QR/manual host seeds the first connect,
 * and this keeps the address correct after the Mac's DHCP lease changes. Resolves are serialized
 * because [NsdManager] rejects overlapping `resolveService` calls with one listener.
 */
class LanDiscovery(
  context: Context,
  room: String,
  /** Whether to hold the Wi-Fi multicast lock. A Wi-Fi client needs it to hear mDNS; on the phone's own hotspot the packets arrive without it. */
  private val multicast: Boolean,
  private val onFound: (host: String, port: Int) -> Unit,
  private val log: (String) -> Unit,
) {
  private val appCtx = context.applicationContext
  private val nsd = appCtx.getSystemService(Context.NSD_SERVICE) as NsdManager
  private val expectedRid = serviceId(room)

  private val multicastLock = (appCtx.getSystemService(Context.WIFI_SERVICE) as WifiManager)
    .createMulticastLock("linktomac-mdns")
    .apply { setReferenceCounted(false) }

  @Volatile private var running = false
  private val pending = ArrayDeque<NsdServiceInfo>()
  private var resolving = false
  /** Bumped per resolveService call; the watchdog only clears the resolve it armed for. */
  private var resolveGen = 0
  private val watchdog = Handler(Looper.getMainLooper())

  fun start() {
    if (running) return
    running = true
    try {
      if (multicast) multicastLock.acquire()
      nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener)
    } catch (e: Exception) {
      log("mdns start failed: ${e.message}")
      // Leave no residue: a held multicast lock drains the battery for the whole Wi-Fi
      // session, and running=true would make every later start() a no-op (LAN auto-heal dead).
      releaseFailedStart()
    }
  }

  /** Roll back a failed start so a later [start] can retry cleanly. */
  private fun releaseFailedStart() {
    running = false
    if (multicastLock.isHeld) try { multicastLock.release() } catch (e: Exception) {}
  }

  fun stop() {
    if (!running) return
    running = false
    try {
      nsd.stopServiceDiscovery(discoveryListener)
    } catch (e: Exception) {
      // not registered / already stopped
    }
    if (multicastLock.isHeld) try { multicastLock.release() } catch (e: Exception) {}
  }

  private val discoveryListener = object : NsdManager.DiscoveryListener {
    override fun onDiscoveryStarted(serviceType: String) { log("mdns: discovery started") }
    override fun onDiscoveryStopped(serviceType: String) { log("mdns: discovery stopped") }
    override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
      log("mdns discovery start failed: $errorCode")
      releaseFailedStart()
    }
    override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
    override fun onServiceFound(serviceInfo: NsdServiceInfo) {
      val ours = serviceInfo.serviceType.trimEnd('.').endsWith(SERVICE_TYPE.trimEnd('.'))
      log(if (ours) "mdns: a service was seen" else "mdns: a service of another type was seen")
      if (ours) enqueue(serviceInfo)
    }
    override fun onServiceLost(serviceInfo: NsdServiceInfo) { log("mdns: a service went away") }
  }

  @Synchronized
  private fun enqueue(info: NsdServiceInfo) {
    pending.add(info)
    resolveNext()
  }

  @Synchronized
  private fun resolveNext() {
    if (resolving || pending.isEmpty() || !running) return
    resolving = true
    val gen = ++resolveGen
    val info = pending.poll()
    try {
      nsd.resolveService(info, resolveListener)
      // NsdManager resolve callbacks can simply never fire (framework flakiness); without a
      // watchdog `resolving` stays true forever and every later resolve stalls behind it.
      watchdog.postDelayed({ onResolveTimeout(gen) }, RESOLVE_TIMEOUT_MS)
    } catch (e: Exception) {
      resolving = false
      resolveNext()
    }
  }

  @Synchronized
  private fun onResolveTimeout(gen: Int) {
    if (resolving && gen == resolveGen) {
      log("mdns: resolve watchdog fired, moving on")
      resolving = false
      resolveNext()
    }
  }

  private val resolveListener = object : NsdManager.ResolveListener {
    override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
      log("mdns: resolve failed (code $errorCode)")
      synchronized(this@LanDiscovery) { resolving = false; resolveNext() }
    }
    override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
      synchronized(this@LanDiscovery) { resolving = false; resolveNext() }
      val rid = serviceInfo.attributes["rid"]?.let { String(it, Charsets.UTF_8) }
      if (rid != expectedRid) { log("mdns: resolved a Mac that is not ours"); return } // a different Mac on the LAN
      val host = LanAddress.pick(addressesOf(serviceInfo)) ?: run { log("mdns: our Mac has no address that can be dialled"); return }
      if (running) {
        log("mdns: found Mac (port ${serviceInfo.port})") // log-privacy: ok — the Mac's Bonjour-advertised LAN WebSocket port (broadcast to the whole network), not the QUIC data-plane port
        onFound(host, serviceInfo.port)
      }
    }
  }

  /** Android 14 reports every address of a service; before that only one. */
  private fun addressesOf(info: NsdServiceInfo): List<InetAddress> =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) info.hostAddresses
    else @Suppress("DEPRECATION") listOfNotNull(info.host)

  companion object {
    const val SERVICE_TYPE = "_linktomac._tcp."
    /** How long one resolveService call may dangle before the watchdog unwedges the queue. */
    private const val RESOLVE_TIMEOUT_MS = 10_000L

    /** Stable per-pairing id = base64url(SHA256(room))[:16]; must match the Mac's LanServer.serviceId. */
    fun serviceId(room: String): String {
      val digest = MessageDigest.getInstance("SHA-256").digest(room.toByteArray(Charsets.UTF_8))
      val b64 = Base64.encodeToString(digest, Base64.NO_WRAP)
      val urlSafe = b64.replace('+', '-').replace('/', '_').replace("=", "")
      return urlSafe.take(16)
    }
  }
}
