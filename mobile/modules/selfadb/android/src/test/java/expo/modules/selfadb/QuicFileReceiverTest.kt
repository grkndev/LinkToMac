package expo.modules.selfadb

import expo.modules.selfadb.quic.CrossResume
import expo.modules.selfadb.quic.PendingJournal
import expo.modules.selfadb.quic.PendingWriter
import expo.modules.selfadb.quic.WsPartialSource
import expo.modules.selfadb.quic.WsRelease
import expo.modules.selfadb.quic.PendingStore
import expo.modules.selfadb.quic.QuicFileReceiver
import expo.modules.selfadb.quic.QuicFileStream.Header
import expo.modules.selfadb.quic.QuicFileStream.WireError
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The phone's rules for a file the Mac pushes over QUIC (stage 2.3): over a fake MediaStore, a fake free-space reading and a manual clock.
 * The byte-moving is the Rust core's job (`tests/client.rs`); this is what decides yes/no, where the file lives, where to resume and when
 * it may be called done.
 */
class QuicFileReceiverTest {
  private val mib = 1024L * 1024
  private val gib = 1024L * mib
  private val margin = 64 * mib
  private val hour = 3_600_000L

  /** MediaStore, as far as the receiver sees it. */
  private class FakeStore : PendingStore {
    class Row(var name: String, var pending: Boolean = true, var ours: Boolean = true, var length: Long = 0, var addedSec: Long = 0, var relPath: String = "") {
      /** What was written through [openWriter] (the receiver's own writes go through a descriptor the fake does not model). */
      var data = ByteArray(0)
    }

    val rows = HashMap<Long, Row>()
    var nextId = 100L
    val created = mutableListOf<Long>()
    val deleted = mutableListOf<Long>()
    val published = mutableListOf<Long>()
    val openedFds = mutableListOf<Int>()
    val closedFds = mutableListOf<Int>()
    var failOpen = false
    var failPublish = false
    var failCreate = false
    var throwOnCreate = false
    private var nextFd = 50

    override fun create(name: String, mime: String, relativePath: String): Long? {
      if (throwOnCreate) throw IllegalStateException("MediaStore exploded")
      if (failCreate) return null
      val id = nextId++
      rows[id] = Row(name, relPath = relativePath)
      created += id
      return id
    }
    override fun inspect(row: Long): PendingStore.Row? = rows[row]?.let { PendingStore.Row(row, it.pending, it.ours, it.addedSec) }
    override fun length(row: Long): Long? = rows[row]?.length
    override fun openRw(row: Long): Int? {
      if (failOpen || rows[row] == null) return null
      return nextFd++.also { openedFds += it }
    }
    override fun closeFd(fd: Int) { closedFds += fd }
    override fun publish(row: Long): Boolean {
      if (failPublish) return false
      val r = rows[row] ?: return false
      r.pending = false
      published += row
      return true
    }
    override fun uri(row: Long) = "content://media/downloads/$row"
    override fun delete(row: Long): Boolean { deleted += row; return rows.remove(row) != null }
    val closedWriters = mutableListOf<Long>()
    override fun openWriter(row: Long): PendingWriter? {
      val r = rows[row] ?: return null
      return object : PendingWriter {
        override fun write(offset: Long, bytes: ByteArray, length: Int) {
          val end = (offset + length).toInt()
          if (r.data.size < end) r.data = r.data.copyOf(end)
          System.arraycopy(bytes, 0, r.data, offset.toInt(), length)
          r.length = maxOf(r.length, end.toLong())
        }
        override fun length(): Long = r.length
        override fun close() { closedWriters += row }
      }
    }
    override fun ownPending(): List<PendingStore.Row> = rows.filter { it.value.pending && it.value.ours }.map { PendingStore.Row(it.key, true, true, it.value.addedSec) }
  }

  private inner class Rig(var free: Long = 100 * gib) {
    val store = FakeStore()
    var clock = 10_000_000_000L
    val logs = mutableListOf<String>()
    val journal = PendingJournal(Files.createTempDirectory("rx").toFile().resolve("journal.json"))
    val receiver = QuicFileReceiver(
      store = store,
      journal = journal,
      freeBytes = { free },
      now = { clock },
      relativePath = { dir -> if (dir.isNullOrEmpty()) "Download/Link to Mac" else "Download/Link to Mac/$dir" },
      sanitizeName = FileSink::sanitize,
      log = { logs += it },
    )
  }

  private fun header(size: Long = 10 * gib, id: String = "0a1b2c3d", name: String = "film.mkv", dir: String? = null) =
    Header(dir = dir, id = id, mime = "video/x-matroska", mtime = 1_700_000_000, name = name, size = size)

  private fun accepted(o: QuicFileReceiver.Offer): QuicFileReceiver.Offer.Accept = o as? QuicFileReceiver.Offer.Accept ?: error("not accepted: $o")

  // ---- the id ----

  @Test
  fun an_id_that_is_not_eight_lower_case_hex_digits_is_refused_before_anything_is_touched() {
    val rig = Rig()
    for (bad in listOf("0A1B2C3D", "0a1b2c3", "0a1b2c3d4", "../../..", "")) {
      assertEquals(QuicFileReceiver.Offer.Refuse(WireError.BAD_ID), rig.receiver.offer(1, header(id = bad)))
    }
    assertTrue(rig.store.created.isEmpty() && rig.store.openedFds.isEmpty())
    assertTrue(rig.journal.all().isEmpty())
  }

  // ---- a new file ----

  @Test
  fun a_new_file_gets_a_pending_row_in_our_folder_a_register_entry_and_a_descriptor() {
    val rig = Rig()
    val offer = accepted(rig.receiver.offer(1, header(size = 5 * gib, name = "../../evil/film.mkv", dir = "Movies")))
    assertEquals(0L, offer.have)
    val row = rig.store.created.single()
    assertEquals("film.mkv", rig.store.rows[row]!!.name) // the name is the sanitised last component
    assertEquals("Download/Link to Mac/Movies", rig.store.rows[row]!!.relPath)
    assertEquals(listOf(offer.fd), rig.store.openedFds)
    val entry = rig.journal.get("0a1b2c3d")!!
    assertEquals(row, entry.row)
    assertEquals(5 * gib, entry.size)
    assertEquals(rig.clock, entry.lastMs)
  }

  @Test
  fun an_empty_file_is_accepted_like_any_other() {
    val rig = Rig(free = margin)
    accepted(rig.receiver.offer(1, header(size = 0)))
  }

  // ---- resume ----

  private fun resumeRig(length: Long, size: Long = 100 * mib): Pair<Rig, Long> {
    val rig = Rig()
    val row = rig.store.nextId++
    rig.store.rows[row] = FakeStore.Row("film.mkv", length = length)
    rig.journal.put(PendingJournal.Entry("0a1b2c3d", row, "film.mkv", null, size, startedMs = 1, lastMs = rig.clock))
    return rig to row
  }

  @Test
  fun have_is_the_file_length_rounded_down_to_a_whole_mebibyte() {
    for ((length, expected) in listOf(0L to 0L, mib - 1 to 0L, mib to mib, mib + 1 to mib, 2 * mib + 999 to 2 * mib, 40 * mib to 40 * mib)) {
      val (rig, row) = resumeRig(length)
      val offer = accepted(rig.receiver.offer(1, header(size = 100 * mib)))
      assertEquals("length $length", expected, offer.have)
      assertTrue("the same row is reused", rig.store.created.isEmpty())
      assertEquals(row, rig.journal.get("0a1b2c3d")!!.row)
    }
  }

  @Test
  fun a_have_beyond_the_size_is_never_offered() {
    // The row is longer than the file should ever be: not a valid partial, so it starts again.
    val (rig, old) = resumeRig(length = 150 * mib, size = 100 * mib)
    val offer = accepted(rig.receiver.offer(1, header(size = 100 * mib)))
    assertEquals(0L, offer.have)
    assertEquals(listOf(old), rig.store.deleted)
    assertEquals(1, rig.store.created.size)
  }

  @Test
  fun a_register_entry_for_a_different_size_does_not_resume() {
    val (rig, old) = resumeRig(length = 30 * mib, size = 100 * mib)
    val offer = accepted(rig.receiver.offer(1, header(size = 200 * mib)))
    assertEquals(0L, offer.have)
    assertEquals(listOf(old), rig.store.deleted)
  }

  @Test
  fun a_row_that_is_gone_or_finished_or_not_ours_is_not_resumed_and_only_our_pending_leftovers_are_deleted() {
    // gone
    run {
      val (rig, row) = resumeRig(30 * mib)
      rig.store.rows.remove(row)
      assertEquals(0L, accepted(rig.receiver.offer(1, header(size = 100 * mib))).have)
      assertTrue("nothing to delete: it is gone", rig.store.deleted.isEmpty())
      assertNotNull(rig.journal.get("0a1b2c3d"))
      assertTrue(rig.journal.get("0a1b2c3d")!!.row != row)
    }
    // no longer pending (somebody published or moved it): somebody's file, hands off
    run {
      val (rig, row) = resumeRig(30 * mib)
      rig.store.rows[row]!!.pending = false
      assertEquals(0L, accepted(rig.receiver.offer(1, header(size = 100 * mib))).have)
      assertTrue("a finished file is never deleted", rig.store.deleted.isEmpty())
      assertNotNull(rig.store.rows[row])
    }
    // another app's row
    run {
      val (rig, row) = resumeRig(30 * mib)
      rig.store.rows[row]!!.ours = false
      assertEquals(0L, accepted(rig.receiver.offer(1, header(size = 100 * mib))).have)
      assertTrue("another app's row is never deleted", rig.store.deleted.isEmpty())
      assertNotNull(rig.store.rows[row])
    }
    // ours and pending but unusable: a leftover we may clean up
    run {
      val (rig, row) = resumeRig(150 * mib, size = 100 * mib)
      assertEquals(0L, accepted(rig.receiver.offer(1, header(size = 100 * mib))).have)
      assertEquals(listOf(row), rig.store.deleted)
    }
  }

  // ---- free space ----

  @Test
  fun free_space_must_cover_what_is_still_to_come_plus_the_margin_exactly() {
    val size = 10 * gib
    val need = size + margin
    val tooLittle = Rig(free = need - 1)
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.SPACE), tooLittle.receiver.offer(1, header(size = size)))
    assertTrue("a refusal for space creates nothing", tooLittle.store.created.isEmpty() && tooLittle.journal.all().isEmpty())
    val enough = Rig(free = need)
    accepted(enough.receiver.offer(1, header(size = size)))
  }

  @Test
  fun a_resumed_file_only_needs_the_rest_not_the_size_again() {
    val (rig, _) = resumeRig(length = 64 * mib, size = 100 * mib)
    rig.free = (100 - 64) * mib + margin // exactly the rest + the margin: the old "rest + size" rule would refuse this
    assertEquals(64 * mib, accepted(rig.receiver.offer(1, header(size = 100 * mib))).have)
    val (rig2, _) = resumeRig(length = 64 * mib, size = 100 * mib)
    rig2.free = (100 - 64) * mib + margin - 1
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.SPACE), rig2.receiver.offer(1, header(size = 100 * mib)))
    assertNotNull("what is already there stays for a later try", rig2.journal.get("0a1b2c3d"))
  }

  // ---- failures while opening ----

  @Test
  fun a_row_that_cannot_be_created_or_opened_is_a_write_refusal_and_leaves_nothing_behind() {
    val noCreate = Rig().also { it.store.failCreate = true }
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.WRITE), noCreate.receiver.offer(1, header()))
    assertTrue(noCreate.journal.all().isEmpty())

    val noOpen = Rig().also { it.store.failOpen = true }
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.WRITE), noOpen.receiver.offer(1, header()))
    assertEquals("the row made for this try is removed again", noOpen.store.created, noOpen.store.deleted)
    assertTrue(noOpen.journal.all().isEmpty())
    // and the slot is free again
    noOpen.store.failOpen = false
    accepted(noOpen.receiver.offer(2, header()))
  }

  @Test
  fun a_resumed_row_that_cannot_be_opened_is_kept_for_the_next_try() {
    val (rig, row) = resumeRig(30 * mib)
    rig.store.failOpen = true
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.WRITE), rig.receiver.offer(1, header(size = 100 * mib)))
    assertTrue(rig.store.deleted.isEmpty())
    assertEquals(row, rig.journal.get("0a1b2c3d")!!.row)
  }

  @Test
  fun a_store_that_throws_is_a_write_refusal_not_a_crash() {
    val rig = Rig().also { it.store.throwOnCreate = true }
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.WRITE), rig.receiver.offer(1, header()))
    accepted(Rig().receiver.offer(1, header())) // and a healthy receiver is unaffected
  }

  // ---- concurrency ----

  @Test
  fun a_third_transfer_at_once_is_too_many_and_a_slot_frees_when_one_ends() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header(id = "00000001", size = mib)))
    accepted(rig.receiver.offer(2, header(id = "00000002", size = mib)))
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.TOO_MANY), rig.receiver.offer(3, header(id = "00000003", size = mib)))
    assertNotNull(rig.receiver.failed(1))
    accepted(rig.receiver.offer(4, header(id = "00000003", size = mib)))
  }

  @Test
  fun the_same_file_twice_at_once_is_busy_not_two_writers_on_one_row() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header(size = mib)))
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.BUSY), rig.receiver.offer(2, header(size = mib)))
    assertEquals(1, rig.store.created.size)
  }

  // ---- finishing ----

  @Test
  fun a_complete_file_is_published_and_forgotten_and_only_then_is_it_ok() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header(size = 5 * mib, dir = "Movies")))
    val row = rig.store.created.single()
    rig.store.rows[row]!!.length = 5 * mib
    val result = rig.receiver.written(1)
    assertEquals(QuicFileReceiver.Written.Ok("content://media/downloads/$row", header(size = 5 * mib, dir = "Movies")), result)
    assertEquals(listOf(row), rig.store.published)
    assertNull("the register forgets a finished file", rig.journal.get("0a1b2c3d"))
    assertNull("and the transfer is over", rig.receiver.failed(1))
  }

  @Test
  fun a_publish_that_fails_is_a_write_error_and_the_row_and_entry_are_kept_for_resume() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header(size = 5 * mib)))
    val row = rig.store.created.single()
    rig.store.rows[row]!!.length = 5 * mib
    rig.store.failPublish = true
    assertEquals(QuicFileReceiver.Written.Failed(WireError.WRITE), rig.receiver.written(1))
    assertNotNull(rig.journal.get("0a1b2c3d"))
    assertNotNull(rig.store.rows[row])
    assertTrue(rig.store.deleted.isEmpty())
  }

  @Test
  fun a_file_of_the_wrong_length_is_not_published() {
    for (length in listOf(5 * mib - 1, 5 * mib + 1, 0L)) {
      val rig = Rig()
      accepted(rig.receiver.offer(1, header(size = 5 * mib)))
      rig.store.rows[rig.store.created.single()]!!.length = length
      assertEquals("length $length", QuicFileReceiver.Written.Failed(WireError.WRITE), rig.receiver.written(1))
      assertTrue(rig.store.published.isEmpty())
      assertNotNull(rig.journal.get("0a1b2c3d"))
    }
  }

  @Test
  fun finishing_something_that_was_never_accepted_is_a_write_error() {
    assertEquals(QuicFileReceiver.Written.Failed(WireError.WRITE), Rig().receiver.written(99))
  }

  // ---- failing ----

  @Test
  fun a_failed_transfer_keeps_its_row_marks_the_time_and_is_reported_once() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header(size = 5 * mib)))
    rig.clock += 777
    assertEquals(header(size = 5 * mib), rig.receiver.failed(1))
    assertEquals(rig.clock, rig.journal.get("0a1b2c3d")!!.lastMs)
    assertEquals(1, rig.store.rows.size)
    assertNull("a second report of the same key is nothing", rig.receiver.failed(1))
  }

  @Test
  fun an_unknown_key_failing_is_nothing() {
    assertNull(Rig().receiver.failed(12345))
  }

  // ---- the janitor ----

  @Test
  fun the_janitor_deletes_only_our_stale_or_unknown_pending_rows_and_nothing_else() {
    val rig = Rig()
    val nowSec = rig.clock / 1000
    fun row(name: String, addedAgoMs: Long, pending: Boolean = true, ours: Boolean = true): Long {
      val id = rig.store.nextId++
      rig.store.rows[id] = FakeStore.Row(name, pending = pending, ours = ours, addedSec = nowSec - addedAgoMs / 1000)
      return id
    }
    fun registered(row: Long, id: String, lastAgoMs: Long) = rig.journal.put(PendingJournal.Entry(id, row, "x", null, 10 * mib, 1, rig.clock - lastAgoMs))

    val fresh = row("fresh", 5 * hour).also { registered(it, "00000001", 6 * hour) }            // exactly 6 h: kept
    val stale = row("stale", 9 * hour).also { registered(it, "00000002", 6 * hour + 1) }        // 6 h and a millisecond: deleted
    val orphanNew = row("orphan-new", 59 * 60_000L)                                              // not in the register, 59 min old: kept (a WS save may be running)
    val orphanOld = row("orphan-old", 61 * 60_000L)                                              // not in the register, 61 min old: deleted
    val foreign = row("foreign", 99 * hour, ours = false)                                        // another app's: untouched
    val finished = row("finished", 99 * hour, pending = false)                                   // not pending: untouched
    val vanished = rig.store.nextId++                                                            // registered, but the row is gone
    registered(vanished, "00000003", 1)

    rig.receiver.sweep()

    assertEquals(setOf(stale, orphanOld), rig.store.deleted.toSet())
    assertEquals(2, rig.store.deleted.size)
    assertNotNull(rig.store.rows[fresh]); assertNotNull(rig.store.rows[orphanNew]); assertNotNull(rig.store.rows[foreign]); assertNotNull(rig.store.rows[finished])
    assertNotNull(rig.journal.get("00000001"))
    assertNull("a deleted row's entry goes with it", rig.journal.get("00000002"))
    assertNull("an entry whose row vanished goes too", rig.journal.get("00000003"))
  }

  @Test
  fun the_janitor_never_touches_a_transfer_that_is_running_however_old_its_entry() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header(size = 5 * mib)))
    val row = rig.store.created.single()
    rig.store.rows[row]!!.addedSec = 0 // ancient
    rig.clock += 30 * hour
    rig.receiver.sweep()
    assertTrue(rig.store.deleted.isEmpty())
    assertNotNull(rig.journal.get("0a1b2c3d"))
  }

  @Test
  fun a_failure_runs_the_janitor_so_an_abandoned_row_does_not_wait_for_the_next_start() {
    val rig = Rig()
    val abandoned = rig.store.nextId++.also { rig.store.rows[it] = FakeStore.Row("old", addedSec = 1) }
    accepted(rig.receiver.offer(1, header(size = mib)))
    rig.receiver.failed(1)
    assertEquals(listOf(abandoned), rig.store.deleted)
    assertEquals("only the row that just failed is left, for its resume", rig.store.created.toSet(), rig.store.rows.keys)
  }

  // ---- privacy ----

  @Test
  fun nothing_it_logs_contains_a_name_an_id_a_folder_or_a_uri() {
    val rig = Rig()
    val h = header(id = "c0ffee11", name = "secret-diary.pdf", dir = "Private")
    accepted(rig.receiver.offer(1, h))
    rig.store.rows[rig.store.created.single()]!!.length = h.size
    rig.receiver.written(1)
    rig.receiver.offer(2, header(id = "bad"))
    rig.receiver.offer(3, header(size = Long.MAX_VALUE / 4))
    rig.receiver.sweep()
    assertTrue(rig.logs.isNotEmpty())
    for (line in rig.logs) {
      for (secret in listOf("c0ffee11", "secret-diary", "Private", "content://", "film.mkv", "0a1b2c3d")) {
        assertFalse("'$line' mentions $secret", line.contains(secret))
      }
    }
  }

  // ---- the partials a restart leaves (stage 2.6) ----

  /** A transfer that wrote [length] bytes, then "the process died": the register and the row stay, nothing is running. */
  private fun leftBehind(rig: Rig, id: String, length: Long, lastAgoMs: Long = hour, name: String = "film.mkv", size: Long = 10 * gib): Long {
    val row = rig.store.nextId++
    rig.store.rows[row] = FakeStore.Row("x", length = length)
    rig.journal.put(PendingJournal.Entry(id, row, name, null, size, rig.clock - lastAgoMs - hour, rig.clock - lastAgoMs))
    return row
  }

  @Test
  fun a_restarted_receiver_lists_what_the_register_and_the_rows_say() {
    val rig = Rig()
    leftBehind(rig, "0a1b2c3d", length = 3 * gib + 5, name = "film.mkv", size = 10 * gib)
    val list = rig.receiver.partials()
    assertEquals(1, list.size)
    assertEquals("0a1b2c3d", list[0].id)
    assertEquals("film.mkv", list[0].name)
    assertEquals(3 * gib + 5, list[0].bytesHeld) // the file's real length, not the announced size
    assertEquals(10 * gib, list[0].total)
    assertEquals(rig.clock - hour, list[0].lastMs)
  }

  @Test
  fun a_listed_partial_resumes_at_the_last_whole_mib_when_the_same_file_is_offered_again() {
    val rig = Rig()
    leftBehind(rig, "0a1b2c3d", length = 3 * mib + mib / 2, size = 8 * mib)
    assertEquals(1, rig.receiver.partials().size)
    val offer = accepted(rig.receiver.offer(1, header(size = 8 * mib)))
    assertEquals(3 * mib, offer.have)
  }

  @Test
  fun six_hours_exactly_is_still_listed_and_a_millisecond_more_is_not() {
    val rig = Rig()
    leftBehind(rig, "11111111", length = mib, lastAgoMs = 6 * hour)
    leftBehind(rig, "22222222", length = mib, lastAgoMs = 6 * hour + 1)
    assertEquals(listOf("11111111"), rig.receiver.partials().map { it.id })
  }

  @Test
  fun an_entry_whose_row_is_gone_not_pending_or_not_ours_is_left_out() {
    val rig = Rig()
    val gone = leftBehind(rig, "aaaaaaaa", length = mib)
    rig.store.rows.remove(gone)
    val published = leftBehind(rig, "bbbbbbbb", length = mib)
    rig.store.rows[published]!!.pending = false
    val foreign = leftBehind(rig, "cccccccc", length = mib)
    rig.store.rows[foreign]!!.ours = false
    leftBehind(rig, "dddddddd", length = mib)
    assertEquals(listOf("dddddddd"), rig.receiver.partials().map { it.id })
  }

  @Test
  fun a_transfer_that_is_running_is_not_listed() {
    val rig = Rig()
    val a = accepted(rig.receiver.offer(1, header(size = 5 * mib)))
    assertNotNull(a)
    assertTrue("the running transfer's entry is its own, not a leftover", rig.receiver.partials().isEmpty())
  }

  @Test
  fun a_row_whose_length_cannot_be_read_is_left_out() {
    val rig = Rig()
    val row = leftBehind(rig, "0a1b2c3d", length = mib)
    rig.store.rows[row]!!.length = -1
    val store = object : PendingStore by rig.store {
      override fun length(row: Long): Long? = null
    }
    val receiver = QuicFileReceiver(store, rig.journal, { rig.free }, { rig.clock }, { "Download/Link to Mac" }, FileSink::sanitize, { rig.logs += it })
    assertTrue(receiver.partials().isEmpty())
  }

  @Test
  fun the_list_is_newest_first_the_same_time_by_id_and_listing_changes_nothing() {
    val rig = Rig()
    leftBehind(rig, "cccccccc", length = mib, lastAgoMs = 3 * hour)
    leftBehind(rig, "bbbbbbbb", length = mib, lastAgoMs = hour)
    leftBehind(rig, "aaaaaaaa", length = mib, lastAgoMs = hour)
    val before = rig.store.rows.size to rig.journal.all().size
    assertEquals(listOf("aaaaaaaa", "bbbbbbbb", "cccccccc"), rig.receiver.partials().map { it.id })
    assertEquals(before, rig.store.rows.size to rig.journal.all().size)
    assertTrue(rig.store.deleted.isEmpty() && rig.logs.isEmpty())
  }

  @Test
  fun the_janitor_and_the_list_agree_a_stale_partial_is_deleted_and_then_not_listed() {
    val rig = Rig()
    val stale = leftBehind(rig, "11111111", length = mib, lastAgoMs = 7 * hour)
    leftBehind(rig, "22222222", length = mib, lastAgoMs = hour)
    rig.receiver.sweep()
    assertEquals(listOf(stale), rig.store.deleted)
    assertEquals(listOf("22222222"), rig.receiver.partials().map { it.id })
  }

  // ---- one file on the other path (stage 2.7): the REAL WebSocket FileInbox and the REAL receiver over the fake store ----

  private val chunkBytes = FileFrame.CHUNK_RAW_BYTES

  private fun piece(seq: Int, size: Int = chunkBytes) = ByteArray(size) { (seq * 31 + it).toByte() }

  private fun whole(count: Int, last: Int): ByteArray = (0 until count).fold(ByteArray(0)) { acc, seq -> acc + piece(seq, if (seq == count - 1) last else chunkBytes) }

  private fun wsFrame(id: String, seq: Int, count: Int, last: Int) = FileFrame(
    op = FileFrame.OP_DATA, mime = "video/x-matroska", name = "film.mkv", dir = null, disp = FileFrame.DISP_SAVE,
    id = id, seq = seq, count = count, bytes = piece(seq, if (seq == count - 1) last else chunkBytes), reason = null,
  )

  private fun wsInbox(rig: Rig, ttlMs: Long = 120_000L, quietReleases: Boolean = false): FileInbox {
    val inbox = FileInbox(Files.createTempDirectory("ws").toFile(), ttlMs, bridge = rig.receiver) { }
    rig.receiver.wsPartials = if (quietReleases) object : WsPartialSource {
      override fun release(id: String, quietForMs: Long) = inbox.release(id, 0)
    } else inbox
    return inbox
  }

  private fun planted(rig: Rig, id: String, data: ByteArray, size: Long, lastAgoMs: Long = hour): Long {
    val row = rig.store.nextId++
    rig.store.rows[row] = FakeStore.Row("x", length = data.size.toLong()).also { it.data = data }
    rig.journal.put(PendingJournal.Entry(id, row, "film.mkv", null, size, rig.clock - lastAgoMs - hour, rig.clock - lastAgoMs))
    return row
  }

  @Test
  fun a_quic_partial_is_continued_by_the_websocket_path_and_published_in_place() {
    val rig = Rig(); val inbox = wsInbox(rig)
    val count = 10; val last = 1234
    val all = whole(count, last)
    val row = planted(rig, "0a1b2c3d", all.copyOfRange(0, 4 * mib.toInt()) + ByteArray(5) { 0x7E }, all.size.toLong()) // 4 MiB, then torn garbage
    val covered = CrossResume.chunks(4 * mib + 5)
    assertEquals(6, covered)
    val first = inbox.accept(wsFrame("0a1b2c3d", 9, count, last)) as FileInbox.Result.Buffered
    assertEquals("the first ack tells the sender where to go on", covered, first.have)
    var done: FileInbox.Result? = null
    for (seq in covered until count - 1) done = inbox.accept(wsFrame("0a1b2c3d", seq, count, last))
    val inPlace = done as FileInbox.Result.DoneInPlace
    assertEquals("content://media/downloads/$row", inPlace.uri)
    assertEquals(all.size.toLong(), inPlace.size)
    assertTrue("every byte in place, and not the torn garbage", all.contentEquals(rig.store.rows[row]!!.data.copyOf(all.size)))
    assertEquals(listOf(row), rig.store.published)
    assertTrue("no copy: no other row was ever made", rig.store.created.isEmpty())
    assertTrue("and the register forgot it", rig.journal.all().isEmpty())
  }

  @Test
  fun the_last_chunk_always_comes_over_the_wire_even_when_the_partial_is_longer_than_the_file() {
    val rig = Rig(); val inbox = wsInbox(rig)
    planted(rig, "0a1b2c3d", ByteArray(13 * mib.toInt()), size = 13 * mib)   // 20.8 chunks held, the file has 20
    val r = inbox.accept(wsFrame("0a1b2c3d", 0, 20, 700)) as FileInbox.Result.Buffered
    assertEquals(19, r.have)
  }

  @Test
  fun while_the_websocket_path_writes_into_a_quic_partial_quic_is_told_busy_and_nothing_sweeps_it() {
    val rig = Rig(); val inbox = wsInbox(rig)
    val row = planted(rig, "0a1b2c3d", whole(10, 100).copyOfRange(0, 3 * mib.toInt()), size = 10L * chunkBytes)
    inbox.accept(wsFrame("0a1b2c3d", 9, 10, 100))
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.BUSY), rig.receiver.offer(1, header(size = 10L * chunkBytes)))
    assertTrue("not listed as a leftover while it is being written", rig.receiver.partials().isEmpty())
    rig.clock += 8 * hour                                                  // far past the six hours
    rig.receiver.sweep()
    assertTrue("the janitor leaves a running continuation alone", rig.store.deleted.isEmpty() && rig.store.rows.containsKey(row))
  }

  @Test
  fun the_websocket_ttl_closes_the_continuation_but_never_deletes_the_quic_row() {
    val rig = Rig(); val inbox = wsInbox(rig, ttlMs = 1)
    val row = planted(rig, "0a1b2c3d", whole(10, 100).copyOfRange(0, 3 * mib.toInt()), size = 10L * chunkBytes)
    inbox.accept(wsFrame("0a1b2c3d", 9, 10, 100))
    Thread.sleep(20)
    inbox.accept(wsFrame("ffffffff", 0, 3, 10))               // any frame runs the sweep: the first transfer is abandoned
    assertTrue("the row and its register entry survive the WebSocket timeout", rig.store.rows.containsKey(row) && rig.journal.get("0a1b2c3d") != null)
    assertTrue(row in rig.store.closedWriters)
    assertTrue("and QUIC may take the id again", rig.receiver.offer(1, header(size = 10L * chunkBytes)) is QuicFileReceiver.Offer.Accept)
  }

  @Test
  fun a_quic_partial_that_is_not_usable_leaves_the_websocket_path_on_a_temp_file_of_its_own() {
    for (case in listOf("stale", "published", "foreign", "too long", "bad id")) {
      val rig = Rig(); val inbox = wsInbox(rig)
      val id = if (case == "bad id") "../../x" else "0a1b2c3d"
      val row = planted(rig, if (case == "bad id") "0a1b2c3d" else id, ByteArray(2 * mib.toInt()), size = 8L * mib, lastAgoMs = if (case == "stale") 7 * hour else hour)
      when (case) {
        "published" -> rig.store.rows[row]!!.pending = false
        "foreign" -> rig.store.rows[row]!!.ours = false
        "too long" -> rig.store.rows[row]!!.length = 9L * mib
      }
      val result = inbox.accept(wsFrame(id, 0, 3, 10)) as FileInbox.Result.Buffered
      assertEquals(case, 1, result.have)       // a fresh temp file: one chunk, not a continuation
      assertTrue(case, rig.store.closedWriters.isEmpty())
    }
  }

  @Test
  fun an_offer_takes_over_a_websocket_partial_and_continues_after_the_last_whole_mib() {
    val rig = Rig(); val inbox = wsInbox(rig, quietReleases = true)
    val count = 10; val last = 321
    val all = whole(count, last)
    for (seq in 0 until 4) inbox.accept(wsFrame("0a1b2c3d", seq, count, last))       // 4 chunks over the WebSocket path
    val offer = accepted(rig.receiver.offer(1, header(size = all.size.toLong())))
    assertEquals(CrossResume.quicHaveFromChunks(4), offer.have)
    assertEquals(2 * mib, offer.have)                                                // 4 chunks = 2 560 KiB, rounded down to 2 MiB
    val row = rig.store.created.single()
    // The copy covers the 4 chunks the WebSocket path had in a row; the receiver then reports the last whole MiB of what the row holds.
    assertTrue("the prefix is byte for byte what the WebSocket path stored", all.copyOfRange(0, 4 * chunkBytes).contentEquals(rig.store.rows[row]!!.data.copyOf(4 * chunkBytes)))
    assertNotNull(rig.journal.get("0a1b2c3d"))
    assertTrue("the WebSocket inbox forgot the transfer", inbox.release("0a1b2c3d", 0) is WsRelease.None)
  }

  @Test
  fun a_websocket_transfer_that_is_being_written_right_now_is_not_taken_over() {
    val rig = Rig(); val inbox = wsInbox(rig)        // the real default: a chunk less than 3 s ago is "busy"
    for (seq in 0 until 2) inbox.accept(wsFrame("0a1b2c3d", seq, 10, 50))
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.BUSY), rig.receiver.offer(1, header(size = 10L * chunkBytes)))
    assertTrue("no row was made", rig.store.created.isEmpty())
    assertTrue("and the WebSocket transfer goes on", inbox.accept(wsFrame("0a1b2c3d", 2, 10, 50)) is FileInbox.Result.Buffered)
  }

  @Test
  fun an_existing_quic_partial_wins_over_a_websocket_one_and_the_websocket_file_is_deleted() {
    val rig = Rig(); val inbox = wsInbox(rig, quietReleases = true)
    val all = whole(10, 50)
    inbox.accept(wsFrame("0a1b2c3d", 0, 10, 50))                 // a WebSocket partial first (a temp file of its own)
    planted(rig, "0a1b2c3d", all.copyOfRange(0, 3 * mib.toInt()), size = all.size.toLong())   // then a QUIC partial that got further
    val offer = accepted(rig.receiver.offer(1, header(size = all.size.toLong())))
    assertEquals(3 * mib, offer.have)
    assertTrue("no second row", rig.store.created.isEmpty())
    assertTrue("the WebSocket inbox let go of it", inbox.release("0a1b2c3d", 0) is WsRelease.None)
  }

  @Test
  fun a_websocket_partial_that_does_not_fit_is_dropped_and_no_row_is_left_behind() {
    val rig = Rig(free = 10 * mib); val inbox = wsInbox(rig, quietReleases = true)
    for (seq in 0 until 6) inbox.accept(wsFrame("0a1b2c3d", seq, 10, 50))
    val offer = rig.receiver.offer(1, header(size = 100 * mib))
    assertEquals(QuicFileReceiver.Offer.Refuse(WireError.SPACE), offer)
    assertTrue("nothing half-made stays in the store", rig.store.created.isEmpty() && rig.store.rows.isEmpty())
  }

  @Test
  fun the_logs_of_a_cross_path_transfer_hold_no_name_no_id() {
    val rig = Rig(); val inbox = wsInbox(rig, quietReleases = true)
    for (seq in 0 until 4) inbox.accept(wsFrame("0a1b2c3d", seq, 10, 50))
    rig.receiver.offer(1, header(size = 10L * chunkBytes, name = "payroll.xlsx"))
    val log = rig.logs.joinToString("\n")
    for (secret in listOf("payroll", "xlsx", "0a1b2c3d", "film.mkv")) assertFalse("the log must not hold $secret", log.contains(secret))
  }

  // ---- removing a partial by hand (stage 2.9) ----

  @Test
  fun a_partial_the_user_removes_is_gone_with_its_row_and_the_next_offer_starts_from_zero() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header()))
    val row = rig.store.created.single()
    rig.store.rows[row]!!.length = 5 * mib
    rig.receiver.failed(1)
    assertEquals(1, rig.receiver.partials().size)
    assertTrue(rig.receiver.discard("0a1b2c3d"))
    assertTrue(rig.receiver.partials().isEmpty() && rig.journal.all().isEmpty() && row in rig.store.deleted)
    assertFalse("it is gone already", rig.receiver.discard("0a1b2c3d"))
    assertEquals(0L, accepted(rig.receiver.offer(2, header())).have)
  }

  @Test
  fun a_file_that_is_arriving_cannot_be_removed_whichever_path_it_comes_on() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header(size = 5 * mib)))
    assertFalse(rig.receiver.discard("0a1b2c3d"))
    rig.receiver.failed(1)
    assertNotNull(rig.receiver.claimForWs("0a1b2c3d", 8))
    assertFalse("the WebSocket path is writing it", rig.receiver.discard("0a1b2c3d"))
    assertTrue(rig.store.deleted.isEmpty())
    rig.receiver.wsDone("0a1b2c3d")
    assertTrue(rig.receiver.discard("0a1b2c3d"))
  }

  @Test
  fun removing_never_deletes_a_row_that_is_finished_or_somebody_elses() {
    for (change in listOf<(FakeStore.Row) -> Unit>({ it.pending = false }, { it.ours = false })) {
      val rig = Rig()
      accepted(rig.receiver.offer(1, header()))
      rig.receiver.failed(1)
      change(rig.store.rows.values.single())
      assertTrue(rig.receiver.discard("0a1b2c3d"))
      assertTrue("only the register entry goes", rig.store.deleted.isEmpty() && rig.journal.all().isEmpty())
    }
    val rig = Rig()
    for (bad in listOf("", "../../x", "0A1B2C3D", "99999999")) assertFalse(rig.receiver.discard(bad))
  }

  @Test
  fun an_expired_partial_can_still_be_removed_by_hand() {
    val rig = Rig()
    accepted(rig.receiver.offer(1, header()))
    rig.receiver.failed(1)
    rig.clock += 7 * hour
    assertTrue(rig.receiver.discard("0a1b2c3d"))
    assertEquals(1, rig.store.deleted.size)
  }

  @Test
  fun the_screen_is_told_whenever_the_list_of_partials_may_have_changed() {
    val rig = Rig()
    var told = 0
    rig.receiver.onPartialsChanged = { told++ }
    fun change(what: String, work: () -> Unit) { val before = told; work(); assertTrue(what, told > before) }
    change("accepted") { accepted(rig.receiver.offer(1, header(size = 5 * mib))) }
    change("failed") { rig.receiver.failed(1) }
    change("taken over by the WebSocket path") { rig.receiver.claimForWs("0a1b2c3d", 8) }
    change("given back") { rig.receiver.wsDone("0a1b2c3d") }
    change("removed") { rig.receiver.discard("0a1b2c3d") }
  }
}
