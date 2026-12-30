package expo.modules.selfadb.quic

import java.io.File
import java.io.FileOutputStream
import org.json.JSONObject

/**
 * The register of half-received QUIC files (stage 2.3 of `docs/plans/2026-11-14-quic-data-plane.md`): which MediaStore row belongs to which
 * transfer id, so a transfer that was cut can be resumed and a row nobody will resume can be cleaned up.
 *
 * It lives in `noBackupFilesDir/inbox/journal.json` (a row id means nothing after a restore, so it stays out of Auto Backup) and every change
 * is written to a temporary file and renamed over the real one, so a process death leaves either the old register or the new one, never half
 * of one. A register that cannot be read is an empty one: the worst case is a row that waits for the janitor instead of being resumed.
 *
 * Pure (plain Kotlin + org.json): the ids are checked here too, so nothing but eight lower-case hex digits is ever a key.
 */
class PendingJournal(private val file: File) {
  data class Entry(
    val id: String,
    /** The MediaStore row id of the pending file. */
    val row: Long,
    val name: String,
    val dir: String?,
    val size: Long,
    val startedMs: Long,
    /** The last time this transfer did anything: the janitor deletes an entry that has been quiet for six hours. */
    val lastMs: Long,
  )

  private val entries = LinkedHashMap<String, Entry>()
  private var loaded = false

  @Synchronized
  fun get(id: String): Entry? {
    load()
    return entries[id]
  }

  @Synchronized
  fun all(): List<Entry> {
    load()
    return entries.values.toList()
  }

  /** Stores [entry]. False when the id is not valid (nothing is stored) or the register could not be written (the entry is still known until the process ends). */
  @Synchronized
  fun put(entry: Entry): Boolean {
    if (!QuicFileStream.isId(entry.id)) return false
    load()
    entries[entry.id] = entry
    return persist()
  }

  @Synchronized
  fun touch(id: String, nowMs: Long): Boolean {
    load()
    val current = entries[id] ?: return false
    entries[id] = current.copy(lastMs = nowMs)
    return persist()
  }

  @Synchronized
  fun remove(id: String): Boolean {
    load()
    if (entries.remove(id) == null) return false
    return persist()
  }

  private fun load() {
    if (loaded) return
    loaded = true
    entries.clear()
    val root = try {
      JSONObject(file.readText())
    } catch (e: Exception) {
      return // missing, unreadable or corrupt: an empty register
    }
    for (id in root.keys()) {
      if (!QuicFileStream.isId(id)) continue
      val o = root.optJSONObject(id) ?: continue
      val row = (o.opt("row") as? Number)?.toLong() ?: continue
      val size = (o.opt("size") as? Number)?.toLong() ?: continue
      val started = (o.opt("started") as? Number)?.toLong() ?: continue
      val last = (o.opt("last") as? Number)?.toLong() ?: continue
      val name = o.opt("name") as? String ?: continue
      val dir = o.opt("dir") as? String
      entries[id] = Entry(id, row, name, dir, size, started, last)
    }
  }

  private fun persist(): Boolean = try {
    val root = JSONObject()
    for (e in entries.values) {
      root.put(
        e.id,
        JSONObject().put("row", e.row).put("name", e.name).put("size", e.size).put("started", e.startedMs).put("last", e.lastMs)
          .also { if (e.dir != null) it.put("dir", e.dir) },
      )
    }
    file.parentFile?.mkdirs()
    val tmp = File(file.parentFile, file.name + ".tmp")
    FileOutputStream(tmp).use {
      it.write(root.toString().toByteArray(Charsets.UTF_8))
      it.fd.sync()
    }
    if (!tmp.renameTo(file)) {
      file.delete()
      check(tmp.renameTo(file)) { "rename failed" }
    }
    true
  } catch (e: Exception) {
    false
  }
}
