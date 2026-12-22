package expo.modules.selfadb

import expo.modules.selfadb.quic.FileTransportChoice
import expo.modules.selfadb.quic.FileTransportChoice.Link
import expo.modules.selfadb.quic.LanWait
import expo.modules.selfadb.quic.PeerCaps
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Files that pause until the LAN is back (stage 2.8), driven by fake link events. */
class LanWaitTest {
  @get:Rule val tmp = TemporaryFolder()

  private lateinit var store: FileHistoryStore
  private lateinit var wait: LanWait<String>
  private var link = Link.LAN
  private val caps = PeerCaps()

  @Before fun setUp() { restart() }

  private fun restart() {
    store = FileHistoryStore(File(tmp.root, "history.json"))
    wait = LanWait(rows = { store.list() }, record = { store.upsert(it) }, rebuild = { row -> row.source?.let { "rebuilt ${row.id}" } })
  }

  private val big = FileFrame.MAX_TRANSFER_BYTES.toLong() + 1
  private fun rule(size: Long) = FileTransportChoice.choose(link, caps.caps, size, isClipboardImage = false).orWait(caps.lastSpokeQuic)
  private fun macSays(json: String) = caps.applyStat(JSONObject(json))
  private fun lanUp() { link = Link.LAN }
  private fun lanDown() { link = Link.RELAY; caps.peerWentOffline() }
  private fun resume() = wait.take(ready = caps.quicAvailable(link == Link.LAN)).map { it.second }
  private fun status(id: String) = store.find(id)?.status

  private fun active(id: String, source: String? = "content://x/$id") =
    store.upsert(HistoryEntry(id = id, direction = "out", name = "$id.bin", size = big, ts = 1, status = "active", progress = 40, source = source))

  @Test fun activeThenWaitingThenResumed() {
    macSays("""{"caps":["q1"]}""")
    assertEquals(FileTransportChoice.QUIC, rule(big))
    val row = active("a")
    lanDown()
    assertEquals("nothing is known about the Mac in the gap", FileTransportChoice.WAIT_FOR_LAN, rule(big))
    wait.park(row, "item a")
    assertEquals(HistoryEntry.WAIT_FOR_LAN, status("a"))
    assertEquals("how far it got stays visible", 40, store.find("a")?.progress)
    assertTrue(resume().isEmpty())

    macSays("""{"caps":["q1"]}""") // the relay joined
    assertEquals(FileTransportChoice.WAIT_FOR_LAN, rule(big))
    assertTrue("the relay does not wake it", resume().isEmpty())

    lanDown(); lanUp()
    assertTrue("the LAN link alone, before the Mac's caps, does not wake it", resume().isEmpty())
    macSays("""{"level":50}""")
    assertTrue(resume().isEmpty())
    macSays("""{"caps":["q1"]}""")
    assertEquals(listOf("item a"), resume())
    assertEquals("queued", status("a"))
    assertTrue("a second event starts no second send", resume().isEmpty())
  }

  @Test fun itCanWaitAgain() {
    macSays("""{"caps":["q1"]}""")
    repeat(3) {
      wait.park(active("a"), "item a")
      assertEquals(1, resume().size)
    }
  }

  @Test fun aFileTheRelayCanCarryNeverWaits() {
    val limit = FileFrame.MAX_TRANSFER_BYTES.toLong()
    macSays("""{"caps":["q1"]}""")
    for (size in listOf(1L, limit - 1, limit)) {
      lanUp(); macSays("""{"caps":["q1"]}""")
      assertEquals(FileTransportChoice.QUIC, rule(size))
      lanDown()
      assertEquals(FileTransportChoice.WS, rule(size))
      macSays("""{"caps":["q1"]}""")
      assertEquals(FileTransportChoice.WS, rule(size))
    }
  }

  @Test fun aMacWithoutQuicIsStillTooLarge() {
    link = Link.RELAY
    assertEquals(FileTransportChoice.TOO_LARGE, rule(big))
    macSays("""{"caps":["q1"]}""")
    macSays("""{"caps":[]}""") // it said it can't any more
    assertEquals(FileTransportChoice.TOO_LARGE, rule(big))
  }

  @Test fun aWaitThatWasGivenUpIsNeverSent() {
    macSays("""{"caps":["q1"]}""")
    wait.park(active("a"), "item a")
    assertEquals("item a", wait.cancel("a"))
    assertEquals("cancelled", status("a"))
    assertTrue(resume().isEmpty())
    assertFalse(wait.anyHeld { true })
  }

  @Test fun cancelLeavesARunningSendAlone() {
    active("a")
    assertEquals(null, wait.cancel("a"))
    assertEquals("active", status("a"))
  }

  @Test fun severalResumeOldestFirst() {
    macSays("""{"caps":["q1"]}""")
    for (id in listOf("a", "b", "c")) wait.park(active(id), "item $id")
    assertEquals(listOf("item a", "item b", "item c"), resume())
  }

  @Test fun afterARestartTheFileIsRebuiltFromItsRow() {
    wait.park(active("a"), "item a")
    wait.park(active("shared", source = null), "item shared")
    restart()
    macSays("""{"caps":["q1"]}""")
    assertEquals(listOf("rebuilt a"), resume())
    assertEquals("failed", status("shared"))
  }
}
