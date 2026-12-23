package expo.modules.selfadb

import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test

/** A LAN client whose attempt failed must try again, and one failed attempt must count once (stage 2.11). */
class LanClientRetryTest {
  private data class Status(val status: String, val error: String?, val attempt: Int)

  private val statuses = LinkedBlockingQueue<Status>()
  private val book = LanHostBook()

  private fun client(host: String, port: Int) = LanClient(
    host = host, port = port, key = "", onClipReceived = {}, onStatReceived = {}, onFileReceived = {}, onSmsReceived = {}, onCmdReceived = {},
    onStatus = { status, _, error, attempt -> statuses.add(Status(status, error, attempt)) }, log = {},
  )

  /** Every status up to and including the [n]th failure. */
  private fun untilFailure(n: Int): List<Status> {
    val seen = ArrayList<Status>()
    while (seen.count { it.error != null } < n) {
      val next = statuses.poll(10, TimeUnit.SECONDS)
      assertNotNull("the client stopped trying after ${seen.size} statuses", next)
      seen += next!!
    }
    return seen
  }

  @Test fun aRefusedAttemptIsRetriedAndCountsOnce() {
    val closedPort = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
    val c = client("127.0.0.1", closedPort)
    c.start()
    try {
      val seen = untilFailure(2)
      // The retry announces itself with attempt = 1 and no error: this is the status that used to be counted as a second failure.
      assertEquals(listOf(0, 1, 1, 2), seen.map { it.attempt })
      assertEquals(2, seen.count { book.isFailure(it.status, it.error) })
    } finally { c.shutdown() }
  }

  @Test fun anAddressThatMakesNoUrlIsAFailedAttemptNotTheEndOfTheClient() {
    val c = client("fe80::1%wlan0", 53124)
    c.start()
    try {
      assertEquals(listOf(1, 2), untilFailure(2).filter { it.error != null }.map { it.attempt })
    } finally { c.shutdown() }
  }
}
