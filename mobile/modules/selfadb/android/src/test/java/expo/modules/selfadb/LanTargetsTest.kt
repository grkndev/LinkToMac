package expo.modules.selfadb

import expo.modules.selfadb.LanTargets.Decision
import expo.modules.selfadb.LanTargets.Target
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Which Mac address the LAN client should be on, as networks come and go (plan stage 2b.3). */
class LanTargetsTest {
  private val home = Target("192.168.1.10", 53124)
  private val hot = Target("192.168.43.77", 53124)

  /** The phone, reduced to what decides: its Wi-Fi, its hotspot, the book, and the address the client is on. */
  private inner class Phone {
    val book = LanHostBook()
    var hotspot = false
    var client: Target? = null
    val targets = LanTargets(book) { host -> (hotspot && host.startsWith("192.168.43.")) || (homeWifi && host.startsWith("192.168.1.")) }
    /** The phone's Wi-Fi interface is on the home network (as opposed to Wi-Fi on some other, perhaps routed one). */
    var homeWifi = false

    fun step(): Decision = targets.decide(client).also { d ->
      when (d) {
        is Decision.Dial -> client = d.target
        Decision.Stop -> client = null
        Decision.Keep -> Unit
      }
    }

    fun hints(vararg t: Target): Decision { book.offerHints(t.map { StatLan.Hint(it.host, it.port) }); return step() }
    fun joined() { client!!.let { book.markJoined(it.host, it.port) } }
    fun failed(): Decision { client?.let { book.markFailed(it.host, it.port) }; return step() }
    fun wifi(up: Boolean): Decision {
      targets.onWifi = up
      if (up) book.resetFailures()
      // ConnectionManager.onWifiDown: the client stays only when its address is still within reach.
      if (!up && client?.let { !targets.mayDial(it.host) } == true) client = null
      return step()
    }
  }

  @Test fun aMacOnTheHotspotIsDialledAsSoonAsItSaysWhereItIs() {
    val p = Phone().apply { hotspot = true }
    assertEquals("nothing known yet", Decision.Keep, p.step())
    assertEquals(Decision.Dial(hot), p.hints(hot))
    p.joined()
    assertEquals("the same hint again changes nothing", Decision.Keep, p.hints(hot))
  }

  @Test fun onMobileDataAloneNothingIsDialled() {
    val p = Phone()
    assertEquals(Decision.Keep, p.hints(home, hot))
    p.book.add(home.host, home.port, LanHostBook.Source.SEED)
    assertEquals(Decision.Keep, p.step())
    assertEquals(null, p.client)
  }

  @Test fun onTheHotspotTheHomeAddressIsPassedOverHoweverWellItWorkedBefore() {
    val p = Phone().apply { hotspot = true }
    p.book.markJoined(home.host, home.port) // joined outranks every other source
    assertEquals(Decision.Dial(hot), p.hints(home, hot))
  }

  @Test fun asAWiFiClientEveryAddressMayBeDialledAsBefore() {
    val p = Phone().apply { targets.onWifi = true }
    val routed = Target("10.40.7.9", 53124) // another range of a campus network: not in reach by the hotspot's rule, and still dialled
    assertEquals(Decision.Dial(routed), p.hints(routed))
    p.failed(); p.failed()
    assertEquals("twice failed and no other address: the client goes on by itself", routed, p.client)
  }

  @Test fun theHotspotGoesOffAndComesBack() {
    val p = Phone().apply { hotspot = true }
    p.hints(hot); p.joined()
    p.hotspot = false
    assertEquals("not dialled over mobile data", Decision.Stop, p.failed())
    assertEquals("the hint alone does not start it again", Decision.Keep, p.hints(hot))
    p.hotspot = true
    assertEquals(Decision.Dial(hot), p.hints(hot))
  }

  @Test fun aSecondFailureOnTheHotspotDoesNotStopTheClient() {
    val p = Phone().apply { hotspot = true }
    p.hints(hot)
    repeat(4) { assertEquals(Decision.Keep, p.failed()) }
    assertEquals(hot, p.client)
  }

  @Test fun wiFiGoesAwayUnderALinkOnWiFi() {
    val p = Phone().apply { targets.onWifi = true }
    p.hints(home); p.joined()
    assertEquals(Decision.Keep, p.wifi(false))
    assertEquals(null, p.client)
    assertEquals(Decision.Dial(home), p.wifi(true))
  }

  @Test fun wiFiGoesAwayButTheLinkIsOnTheHotspot() {
    val p = Phone().apply { targets.onWifi = true; hotspot = true }
    p.hints(hot); p.joined()
    assertEquals(Decision.Keep, p.wifi(false))
    assertEquals("the link stays", hot, p.client)
  }

  @Test fun backHomeTheHomeAddressGoesFirstAlthoughTheHotspotsJoinedLast() {
    val p = Phone().apply { targets.onWifi = true; homeWifi = true }
    p.hints(home); p.joined()
    p.wifi(false); p.homeWifi = false; p.hotspot = true
    p.hints(home, hot); p.joined()
    assertEquals(hot, p.client)
    p.hotspot = false; p.failed()
    p.homeWifi = true
    assertEquals("no detour over the stale hotspot address", Decision.Dial(home), p.wifi(true))
  }

  @Test fun onARoutedNetworkTheOldOrderHolds() {
    // Wi-Fi of a campus: neither address is on the phone's own range, so what joined before still goes first.
    val p = Phone().apply { targets.onWifi = true }
    val other = Target("10.40.7.9", 53124)
    p.hints(other); p.joined()
    p.client = null
    assertEquals(Decision.Dial(other), p.hints(home, other))
  }

  @Test fun anAddressOnThePhonesNetworkThatFailsGivesWayToTheOthers() {
    val p = Phone().apply { targets.onWifi = true; homeWifi = true }
    val routed = Target("10.40.7.9", 53124)
    p.hints(home, routed)
    assertEquals(home, p.client)
    p.failed()
    assertEquals(Decision.Dial(routed), p.failed())
  }

  @Test fun discoveryRunsWhereTheMacCanBeAndOnlyUntilThereIsALink() {
    val t = Phone().targets
    assertFalse("mobile data alone", t.wantsDiscovery(linked = false))
    for ((wifi, hotspot) in listOf(true to false, false to true, true to true)) {
      t.onWifi = wifi; t.onHotspot = hotspot
      assertTrue("wifi=$wifi hotspot=$hotspot", t.wantsDiscovery(linked = false))
      assertFalse("linked, wifi=$wifi hotspot=$hotspot", t.wantsDiscovery(linked = true))
    }
    t.onWifi = false
    assertTrue("Wi-Fi went, the hotspot stays", t.wantsDiscovery(linked = false))
    t.onHotspot = false
    assertFalse("both gone", t.wantsDiscovery(linked = false))
  }

  @Test fun fromHomeWiFiToTheHotspotAndBack() {
    val p = Phone().apply { targets.onWifi = true }
    p.hints(home); p.joined()
    p.wifi(false); p.hotspot = true
    assertEquals("the Mac is still at home as far as we know", null, p.client)
    assertEquals(Decision.Dial(hot), p.hints(hot))
    p.joined()
    p.hotspot = false; p.failed()
    assertEquals(null, p.client)
    // Back home: the hotspot's address is the one that joined last, so it is tried first and has to fail before the home one gets its turn,
    // unless the Mac has announced itself again in the meantime.
    p.wifi(true)
    p.hints(home)
    repeat(2) { if (p.client != home) p.failed() }
    assertEquals(home, p.client)
  }

  @Test fun mayDialIsWiFiOrReach() {
    val p = Phone()
    assertFalse(p.targets.mayDial(hot.host))
    p.hotspot = true
    assertTrue(p.targets.mayDial(hot.host)); assertFalse(p.targets.mayDial(home.host))
    p.targets.onWifi = true
    assertTrue(p.targets.mayDial(home.host))
  }

  @Test fun nothingPrintsAnAddress() {
    for (d in listOf(Decision.Dial(hot), Decision.Keep, Decision.Stop)) assertFalse(d.toString().contains("192."))
  }
}
