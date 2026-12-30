package expo.modules.selfadb

import expo.modules.selfadb.quic.PendingJournal
import java.io.File
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The register of half-received QUIC files (stage 2.3): which MediaStore row belongs to which transfer id. It must survive a process death
 * (so it is a file, written atomically) and must never let an id that is not 8 lower-case hex digits near a key.
 */
class PendingJournalTest {
  private fun entry(id: String = "0a1b2c3d", row: Long = 42, name: String = "film.mkv", dir: String? = null, last: Long = 5_000) =
    PendingJournal.Entry(id = id, row = row, name = name, dir = dir, size = 3_000_000_000L, startedMs = 1_000, lastMs = last)

  private fun fresh(): File = File(Files.createTempDirectory("journal").toFile(), "journal.json")

  @Test
  fun an_entry_survives_a_new_instance() {
    val file = fresh()
    assertTrue(PendingJournal(file).put(entry(dir = "Photos/2026", name = "ünïcode ✓.jpg")))
    val back = PendingJournal(file).get("0a1b2c3d")
    assertEquals(entry(dir = "Photos/2026", name = "ünïcode ✓.jpg"), back)
  }

  @Test
  fun a_missing_dir_stays_missing_and_other_ids_are_not_found() {
    val file = fresh()
    PendingJournal(file).put(entry())
    val journal = PendingJournal(file)
    assertNull(journal.get("0a1b2c3d")!!.dir)
    assertNull(journal.get("ffffffff"))
  }

  @Test
  fun an_id_that_is_not_eight_lower_case_hex_digits_is_never_stored() {
    val file = fresh()
    val journal = PendingJournal(file)
    for (bad in listOf("0A1B2C3D", "0a1b2c3", "0a1b2c3d4", "zzzzzzzz", "../../et", "", "0a1b 2c3", "0a1b2c3\n")) {
      assertFalse("'$bad'", journal.put(entry(id = bad)))
      assertNull("'$bad'", journal.get(bad))
    }
    assertTrue(journal.all().isEmpty())
    assertFalse("nothing was written for a refused id", file.exists())
  }

  @Test
  fun a_corrupt_file_is_an_empty_register_and_the_next_write_repairs_it() {
    val file = fresh()
    file.writeText("{ this is not json")
    val journal = PendingJournal(file)
    assertTrue(journal.all().isEmpty())
    assertTrue(journal.put(entry()))
    assertEquals(entry(), PendingJournal(file).get("0a1b2c3d"))
  }

  @Test
  fun a_file_of_the_wrong_shape_is_an_empty_register_too() {
    val file = fresh()
    file.writeText("""{"0a1b2c3d":"not an object","ffffffff":{"row":"x"}}""")
    assertTrue(PendingJournal(file).all().isEmpty())
  }

  @Test
  fun a_write_goes_through_a_temporary_file_that_is_not_left_behind() {
    val file = fresh()
    File(file.parentFile, "journal.json.tmp").writeText("stale half write")
    val journal = PendingJournal(file)
    assertTrue(journal.put(entry()))
    assertFalse(File(file.parentFile, "journal.json.tmp").exists())
    assertEquals(entry(), PendingJournal(file).get("0a1b2c3d"))
  }

  @Test
  fun remove_and_touch_are_persisted() {
    val file = fresh()
    val journal = PendingJournal(file)
    journal.put(entry(id = "0a1b2c3d"))
    journal.put(entry(id = "11111111", row = 7))
    assertTrue(journal.touch("11111111", 9_999))
    assertTrue(journal.remove("0a1b2c3d"))
    val back = PendingJournal(file)
    assertNull(back.get("0a1b2c3d"))
    assertEquals(9_999, back.get("11111111")!!.lastMs)
    assertEquals(1_000, back.get("11111111")!!.startedMs)
    assertFalse("touching an unknown id is nothing", back.touch("22222222", 1))
    assertFalse("removing an unknown id is nothing", back.remove("22222222"))
  }

  @Test
  fun a_directory_that_cannot_be_written_fails_quietly() {
    val blocker = File(Files.createTempDirectory("journal").toFile(), "blocker").apply { writeText("a file, not a directory") }
    val journal = PendingJournal(File(blocker, "journal.json"))
    assertFalse(journal.put(entry()))
    assertNotNull("the entry is still known in memory for this run", journal.get("0a1b2c3d"))
  }

  @Test
  fun the_parent_directory_is_created_when_it_is_missing() {
    val root = Files.createTempDirectory("journal").toFile()
    val file = File(root, "inbox/deeper/journal.json")
    assertTrue(PendingJournal(file).put(entry()))
    assertTrue(file.exists())
  }
}
