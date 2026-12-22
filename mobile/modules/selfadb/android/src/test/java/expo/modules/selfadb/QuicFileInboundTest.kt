package expo.modules.selfadb

import expo.modules.selfadb.quic.FileAnswer
import expo.modules.selfadb.quic.FileLink
import expo.modules.selfadb.quic.PendingJournal
import expo.modules.selfadb.quic.PendingStore
import expo.modules.selfadb.quic.QuicFileInbound
import expo.modules.selfadb.quic.QuicFileReceiver
import expo.modules.selfadb.quic.QuicFileStream.Header
import expo.modules.selfadb.quic.QuicFileStream.WireError
import java.nio.file.Files
import java.util.concurrent.Executor
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The glue between the Rust client's file events and the receiver's rules (stage 2.3): events come in on the client's thread and must be
 * handled on the glue's own executor, every answer goes back through the link, and the app hears about a finished or failed file.
 */
class QuicFileInboundTest {
  private val mib = 1024L * 1024

  private class Store : PendingStore {
    var nextId = 1L
    val rows = HashMap<Long, Long>() // row -> length
    val closed = mutableListOf<Int>()
    var published = false
    override fun create(name: String, mime: String, relativePath: String): Long = nextId++.also { rows[it] = 0 }
    override fun inspect(row: Long) = rows[row]?.let { PendingStore.Row(row, true, true, 0) }
    override fun length(row: Long) = rows[row]
    override fun openRw(row: Long): Int = 7
    override fun closeFd(fd: Int) { closed += fd }
    override fun publish(row: Long): Boolean { published = true; return true }
    override fun uri(row: Long) = "content://media/downloads/$row"
    override fun delete(row: Long): Boolean = rows.remove(row) != null
    override fun ownPending() = rows.keys.map { PendingStore.Row(it, true, true, 0) }
    override fun openWriter(row: Long): expo.modules.selfadb.quic.PendingWriter? = null
  }

  private class Link : FileLink {
    val decisions = mutableListOf<List<Long>>()
    val finishes = mutableListOf<Pair<Long, Int>>()
    var answer = FileAnswer.DELIVERED
    var finishDelivered = true
    override fun decide(key: Long, have: Long, fd: Int, err: Int): FileAnswer { decisions += listOf(key, have, fd.toLong(), err.toLong()); return answer }
    override fun finish(key: Long, err: Int): Boolean { finishes += key to err; return finishDelivered }
    val cancels = mutableListOf<Long>()
    override fun cancel(key: Long): Boolean { cancels += key; return true }
  }

  private class Heard : QuicFileInbound.Listener {
    val saved = mutableListOf<Pair<String, Header>>()
    val failed = mutableListOf<Pair<Header, WireError?>>()
    override fun onSaved(uri: String, header: Header) { saved += uri to header }
    override fun onFailed(header: Header, code: WireError?) { failed += header to code }
    val progress = mutableListOf<Pair<String, Long>>()
    override fun onProgress(header: Header, done: Long) { progress += header.id to done }
  }

  private class Rig {
    val store = Store()
    val link = Link()
    val heard = Heard()
    val queued = ArrayDeque<Runnable>()
    val executor = Executor { queued.addLast(it) }
    val receiver = QuicFileReceiver(
      store = store,
      journal = PendingJournal(Files.createTempDirectory("in").toFile().resolve("journal.json")),
      freeBytes = { 1L shl 40 },
      now = { 1_000_000 },
      relativePath = { "Download/Link to Mac" },
      sanitizeName = FileSink::sanitize,
      log = {},
    )
    val inbound = QuicFileInbound(receiver, link, executor, heard, log = {})
    fun drain() { while (queued.isNotEmpty()) queued.removeFirst().run() }
    fun offer(key: Long = 5, id: String = "0a1b2c3d", size: Long = 3L * 1024 * 1024) = inbound.onFileOffer(key, id, "a.bin", null, "application/octet-stream", size, 1)
  }

  @Test
  fun events_are_handled_on_the_executor_not_on_the_callers_thread() {
    val rig = Rig()
    rig.offer()
    assertTrue("nothing happened yet", rig.link.decisions.isEmpty() && rig.store.rows.isEmpty())
    rig.drain()
    assertEquals(1, rig.link.decisions.size)
  }

  @Test
  fun an_acceptable_offer_is_answered_with_have_and_the_descriptor() {
    val rig = Rig()
    rig.offer(key = 5)
    rig.drain()
    assertEquals(listOf(listOf(5L, 0L, 7L, 0L)), rig.link.decisions)
  }

  @Test
  fun a_refused_offer_is_answered_with_the_error_number_and_no_descriptor() {
    val rig = Rig()
    rig.offer(key = 6, id = "BAD")
    rig.drain()
    assertEquals(listOf(listOf(6L, 0L, -1L, WireError.BAD_ID.number.toLong())), rig.link.decisions)
    assertTrue(rig.heard.failed.isEmpty() && rig.store.closed.isEmpty())
  }

  @Test
  fun a_written_file_is_published_then_finished_ok_and_the_app_hears_about_it() {
    val rig = Rig()
    rig.offer(key = 5, size = 3 * mib)
    rig.drain()
    rig.store.rows[1] = 3 * mib
    rig.inbound.onFileWritten(5)
    rig.drain()
    assertEquals(listOf(5L to 0), rig.link.finishes)
    assertEquals("content://media/downloads/1", rig.heard.saved.single().first)
    assertEquals("a.bin", rig.heard.saved.single().second.name)
  }

  @Test
  fun a_file_that_cannot_be_published_is_finished_with_write_and_the_app_hears_a_failure() {
    val rig = Rig()
    rig.offer(key = 5, size = 3 * mib)
    rig.drain()
    rig.store.rows[1] = 3 * mib - 1
    rig.inbound.onFileWritten(5)
    rig.drain()
    assertEquals(listOf(5L to WireError.WRITE.number), rig.link.finishes)
    assertEquals(WireError.WRITE, rig.heard.failed.single().second)
    assertTrue(rig.heard.saved.isEmpty())
  }

  @Test
  fun a_failed_transfer_is_reported_with_its_code_and_zero_means_the_link_broke() {
    val rig = Rig()
    rig.offer(key = 5)
    rig.offer(key = 6, id = "11111111")
    rig.drain()
    rig.inbound.onFileFailed(5, WireError.SIZE.number)
    rig.inbound.onFileFailed(6, 0)
    rig.drain()
    assertEquals(listOf<WireError?>(WireError.SIZE, null), rig.heard.failed.map { it.second })
    assertTrue(rig.link.finishes.isEmpty())
  }

  @Test
  fun a_failure_for_an_unknown_key_or_a_number_nobody_knows_is_harmless() {
    val rig = Rig()
    rig.inbound.onFileFailed(99, 3)
    rig.offer(key = 5)
    rig.drain()
    rig.inbound.onFileFailed(5, 99)
    rig.drain()
    assertEquals(listOf<WireError?>(null), rig.heard.failed.map { it.second })
  }

  @Test
  fun a_descriptor_that_never_reached_the_core_is_closed_here_and_one_the_core_took_is_not() {
    val gone = Rig().also { it.link.answer = FileAnswer.NO_LINK }
    gone.offer(); gone.drain()
    assertEquals(listOf(7), gone.store.closed)
    assertEquals("the transfer is over: a new one is accepted", 1, gone.receiver.run { offer(9, Header(null, "22222222", "a/b", 1, "b", 1)); 1 })

    val late = Rig().also { it.link.answer = FileAnswer.LATE }
    late.offer(); late.drain()
    assertTrue("the core already closed it: closing it again could close somebody else's descriptor", late.store.closed.isEmpty())
  }

  @Test
  fun a_late_finish_is_nothing_to_worry_about() {
    val rig = Rig()
    rig.offer(key = 5, size = 3 * mib); rig.drain()
    rig.store.rows[1] = 3 * mib
    rig.link.finishDelivered = false
    rig.inbound.onFileWritten(5); rig.drain()
    assertEquals(1, rig.link.finishes.size)
  }

  @Test
  fun a_receiver_that_throws_does_not_take_the_callback_thread_down() {
    val rig = Rig()
    rig.store.rows.clear()
    val broken = QuicFileInbound(
      QuicFileReceiver(
        store = object : PendingStore by rig.store { override fun create(name: String, mime: String, relativePath: String): Long? = throw IllegalStateException("boom") },
        journal = PendingJournal(Files.createTempDirectory("in").toFile().resolve("j.json")),
        freeBytes = { 1L shl 40 }, now = { 1 }, relativePath = { "x" }, sanitizeName = FileSink::sanitize, log = {},
      ),
      rig.link, rig.executor, rig.heard, log = {},
    )
    broken.onFileOffer(1, "0a1b2c3d", "a.bin", null, "x/y", 1, 1)
    rig.drain()
    assertEquals(WireError.WRITE.number.toLong(), rig.link.decisions.single()[3])
  }

  @Test
  fun progress_reaches_the_app_only_for_a_file_that_is_running() {
    val rig = Rig()
    rig.offer(key = 5)
    rig.inbound.onFileReceiveProgress(5, mib)
    rig.inbound.onFileReceiveProgress(77, mib)
    rig.inbound.onFileFailed(5, 0)
    rig.inbound.onFileReceiveProgress(5, 2 * mib) // a straggler after the end must not bring the bar back
    rig.drain()
    assertEquals(listOf("0a1b2c3d" to mib), rig.heard.progress)
  }

  @Test
  fun a_cancel_here_stops_every_file_that_is_arriving_and_ends_as_cancelled_with_the_partial_kept() {
    val rig = Rig()
    rig.offer(key = 5)
    rig.offer(key = 6, id = "11111111")
    rig.drain()
    rig.inbound.cancelAll()
    rig.drain()
    assertEquals(setOf(5L, 6L), rig.link.cancels.toSet())
    rig.inbound.onFileFailed(5, WireError.CANCELLED.number)
    rig.inbound.onFileFailed(6, WireError.CANCELLED.number)
    rig.drain()
    assertEquals(listOf<WireError?>(WireError.CANCELLED, WireError.CANCELLED), rig.heard.failed.map { it.second })
    assertEquals(setOf("0a1b2c3d", "11111111"), rig.receiver.partials().map { it.id }.toSet())
    rig.inbound.cancelAll()
    rig.drain()
    assertEquals("nothing is running any more", 2, rig.link.cancels.size)
  }
}
