package expo.modules.selfadb

import java.net.Inet6Address
import java.net.InetAddress
import okhttp3.Request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LanAddressTest {
  private val v4 = InetAddress.getByName("192.168.1.10")
  private val v6 = InetAddress.getByName("2001:db8::7")
  private val linkLocal = Inet6Address.getByAddress(null, InetAddress.getByName("fe80::1").address, 3)

  @Test fun anIpv6AddressIsBracketedInTheUrlOnly() {
    assertEquals("ws://192.168.1.10:53124/ws", LanAddress.wsUrl("192.168.1.10", 53124))
    assertEquals("ws://[2001:db8::7]:53124/ws", LanAddress.wsUrl("2001:db8::7", 53124))
  }

  @Test fun okHttpTakesEveryUrlOfADialableAddress() {
    for (host in listOf("192.168.1.10", "2001:db8::7", v6.hostAddress!!)) {
      assertTrue(LanAddress.isDialable(host))
      assertEquals(53124, Request.Builder().url(LanAddress.wsUrl(host, 53124)).build().url.port)
    }
  }

  @Test fun anAddressWithAZoneOrNoneCannotBeDialled() {
    assertFalse(LanAddress.isDialable("fe80::1%wlan0"))
    assertFalse(LanAddress.isDialable(" "))
  }

  @Test fun ipv4IsPickedFirstAndLinkLocalNever() {
    assertEquals("192.168.1.10", LanAddress.pick(listOf(linkLocal, v6, v4)))
    assertEquals(v6.hostAddress, LanAddress.pick(listOf(linkLocal, v6)))
    assertNull(LanAddress.pick(listOf(linkLocal)))
    assertNull(LanAddress.pick(emptyList()))
  }
}
