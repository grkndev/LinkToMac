package expo.modules.selfadb

import expo.modules.selfadb.LocalReach.Address
import expo.modules.selfadb.LocalReach.Interface
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Which Mac address is worth dialling directly (plan stage 2b.2). */
class LocalReachTest {
  private fun nif(
    ip: String, prefix: Int, up: Boolean = true, loopback: Boolean = false, pointToPoint: Boolean = false, carrierOrVpn: Boolean = false,
    joined: Boolean = false,
  ) = Interface(up, loopback, pointToPoint, carrierOrVpn, joined, listOf(Address(ip, prefix)))

  private val hotspot = nif("192.168.43.1", 24)
  private val cellular = nif("10.20.30.41", 29, carrierOrVpn = true)

  @Test fun aMacOnTheHotspotIsReachable() {
    assertTrue(LocalReach.reachable("192.168.43.77", listOf(cellular, hotspot)))
  }

  @Test fun aMacElsewhereIsNot() {
    assertFalse(LocalReach.reachable("192.168.1.10", listOf(cellular, hotspot)))
    assertFalse(LocalReach.reachable("192.168.44.77", listOf(hotspot)))
    assertFalse(LocalReach.reachable("192.168.43.77", listOf(cellular)))
    assertFalse(LocalReach.reachable("192.168.43.77", emptyList()))
  }

  @Test fun theCarriersNetworkIsNeverSearched() {
    // The Mac's home address happens to lie in the operator's private range: it must not be dialled there.
    assertFalse(LocalReach.reachable("10.20.30.42", listOf(cellular)))
    assertTrue("the same numbers on a network of our own", LocalReach.reachable("10.20.30.42", listOf(nif("10.20.30.41", 29))))
    assertFalse("a VPN", LocalReach.reachable("10.8.0.5", listOf(nif("10.8.0.2", 24, carrierOrVpn = true))))
  }

  /** first host, last host, the addresses just outside, for the sizes at and between the limits. */
  @Test fun theEdgesOfTheNetwork() {
    data class Case(val own: String, val prefix: Int, val inside: List<String>, val outside: List<String>)
    val cases = listOf(
      Case("192.168.43.1", 24, listOf("192.168.43.2", "192.168.43.254"), listOf("192.168.43.0", "192.168.43.255", "192.168.42.254", "192.168.44.1")),
      Case("172.20.10.1", 28, listOf("172.20.10.2", "172.20.10.14"), listOf("172.20.10.0", "172.20.10.15", "172.20.10.16")),
      Case("10.0.0.1", 30, listOf("10.0.0.2"), listOf("10.0.0.0", "10.0.0.3", "10.0.0.4")),
      Case("10.5.0.1", 16, listOf("10.5.0.2", "10.5.1.0", "10.5.255.254"), listOf("10.5.0.0", "10.5.255.255", "10.4.255.254", "10.6.0.1")),
      Case("192.168.43.200", 25, listOf("192.168.43.129", "192.168.43.254"), listOf("192.168.43.127", "192.168.43.128", "192.168.43.255")),
    )
    for (c in cases) {
      for (ip in c.inside) assertTrue("$ip in ${c.own}/${c.prefix}", LocalReach.reachable(ip, listOf(nif(c.own, c.prefix))))
      for (ip in c.outside) assertFalse("$ip not in ${c.own}/${c.prefix}", LocalReach.reachable(ip, listOf(nif(c.own, c.prefix))))
    }
  }

  @Test fun networksThatAreTooBigOrTooSmallDoNotCount() {
    assertFalse(LocalReach.reachable("10.1.2.3", listOf(nif("10.0.0.1", 8))))
    assertFalse(LocalReach.reachable("10.0.2.3", listOf(nif("10.0.0.1", 15))))
    assertFalse(LocalReach.reachable("10.0.0.1", listOf(nif("10.0.0.0", 31))))
    assertFalse(LocalReach.reachable("10.0.0.2", listOf(nif("10.0.0.1", 32))))
  }

  @Test fun thePhoneItselfIsNotTheMac() {
    assertFalse(LocalReach.reachable("192.168.43.1", listOf(hotspot)))
    // Two interfaces on overlapping networks: the phone's address on one of them is still the phone.
    assertFalse(LocalReach.reachable("192.168.43.9", listOf(hotspot, nif("192.168.43.9", 24))))
  }

  @Test fun anInterfaceThatCannotCarryTheLinkDoesNotCount() {
    assertFalse("down", LocalReach.reachable("192.168.43.77", listOf(nif("192.168.43.1", 24, up = false))))
    assertFalse("loopback", LocalReach.reachable("192.168.43.77", listOf(nif("192.168.43.1", 24, loopback = true))))
    assertFalse("point to point", LocalReach.reachable("192.168.43.77", listOf(nif("192.168.43.1", 24, pointToPoint = true))))
    assertTrue("one good one is enough", LocalReach.reachable("192.168.43.77", listOf(nif("192.168.43.1", 24, up = false), hotspot)))
  }

  @Test fun aLocalNetworkCountsEvenWhenACarrierUsesTheSameRange() {
    assertTrue(LocalReach.reachable("10.20.30.42", listOf(cellular, nif("10.20.30.1", 24))))
  }

  @Test fun onlyAPlainPrivateIpv4IsAnAddress() {
    val wide = listOf(hotspot, nif("8.8.8.1", 24), nif("169.254.1.1", 16))
    for (bad in listOf("", "mac.local", "8.8.8.8", "169.254.1.2", "192.168.43", "192.168.43.077", "192.168.43.300", "fe80::1", "fd00::2", "192.168.43.77:53124", " 192.168.43.77")) {
      assertFalse("'$bad'", LocalReach.reachable(bad, wide))
    }
  }

  // --- is the phone's own hotspot on (stage 2b.4)?

  @Test fun theHotspotIsANetworkOfThePhonesOwn() {
    assertTrue(LocalReach.ownNetwork(listOf(cellular, hotspot)))
    assertTrue("USB tethering looks the same", LocalReach.ownNetwork(listOf(nif("192.168.55.1", 24))))
  }

  @Test fun aNetworkThePhoneHasJoinedIsNotItsOwn() {
    val wifi = nif("192.168.1.20", 24, joined = true)
    assertFalse(LocalReach.ownNetwork(listOf(cellular, wifi)))
    assertTrue("Wi-Fi and hotspot at once", LocalReach.ownNetwork(listOf(wifi, hotspot)))
    assertTrue("a joined network still counts for reaching the Mac", LocalReach.reachable("192.168.1.10", listOf(wifi)))
  }

  @Test fun whatIsAlwaysThereDoesNotLookLikeAHotspot() {
    // Otherwise the search for the Mac would run all day on mobile data.
    val idle = listOf(cellular, nif("127.0.0.1", 8, loopback = true), nif("10.8.0.2", 24, carrierOrVpn = true), nif("192.168.43.1", 24, up = false),
      nif("192.0.0.4", 32), nif("10.0.0.1", 8), nif("192.168.43.1", 24, pointToPoint = true), nif("169.254.3.4", 16))
    for (one in idle) assertFalse(LocalReach.ownNetwork(listOf(one)))
    assertFalse(LocalReach.ownNetwork(idle))
    assertFalse(LocalReach.ownNetwork(emptyList()))
  }

  @Test fun nothingPrintsAnAddress() {
    assertEquals("Interface(up=true, carrierOrVpn=false, 1 address(es))", hotspot.toString())
  }
}
