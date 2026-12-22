package expo.modules.selfadb

import java.io.IOException
import java.net.ConnectException
import java.net.ProtocolException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import org.junit.Assert.assertEquals
import org.junit.Test

class LinkErrorTest {
  @Test fun aRefusedConnectionKeepsItsErrnoAndLosesTheAddress() {
    val cause = ConnectException("failed to connect to /192.168.1.10 (port 53124): connect failed: ECONNREFUSED (Connection refused)")
    val e = ConnectException("Failed to connect to /192.168.1.10:53124").apply { initCause(cause) }
    assertEquals("ConnectException, ECONNREFUSED", LinkError.describe(e))
  }

  @Test fun aConnectionWithNoKnownCauseIsJustItsClass() {
    assertEquals("ConnectException", LinkError.describe(ConnectException("Failed to connect to /[fe80::1%wlan0]:53124")))
  }

  @Test fun theRelaysNameIsNeverRepeated() {
    assertEquals("UnknownHostException", LinkError.describe(UnknownHostException("Unable to resolve host \"relay.example\": No address associated with hostname")))
    assertEquals("UnknownHostException", LinkError.describe(UnknownHostException("ERELAY.example")))
  }

  @Test fun aTimeoutAndAnHttpStatusAreKept() {
    assertEquals("SocketTimeoutException, timeout", LinkError.describe(SocketTimeoutException("failed to connect to /192.168.1.10 (port 53124) after 10000ms: isConnected failed: timed out")))
    assertEquals("ProtocolException, HTTP 502", LinkError.describe(ProtocolException("Expected HTTP 101 response but was '502 Bad Gateway'")))
  }

  @Test fun aMissingMessageAnAnonymousClassAndACauseLoopAreFine() {
    assertEquals("IOException", LinkError.describe(IOException()))
    assertEquals("Exception", LinkError.describe(object : IOException("x") {}))
    val a = IOException("a"); val b = IOException("b", a); a.initCause(b)
    assertEquals("IOException", LinkError.describe(a))
  }
}
