package expo.modules.selfadb.quic

import expo.modules.selfadb.quic.QuicFileStream.Header
import expo.modules.selfadb.quic.QuicFileStream.WireError

/**
 * The phone's rules for a file the Mac pushes over QUIC (stage 2.3 of `docs/plans/2026-11-14-quic-data-plane.md`): yes or no, where the file
 * lives, where to resume, and when it may be called done. The bytes are moved by the Rust core into the descriptor [offer] hands back.
 *
 * **Why the data goes straight into a pending MediaStore row** (stage 0.10): the old path wrote a private temporary file and copied it into
 * Downloads at the end: twice the disk during the transfer and, at 10 GiB, 25 more seconds after the last byte. A row with `IS_PENDING=1`
 * is invisible to every other app, can be written through an `"rw"` descriptor and is published by flipping one column.
 *
 * **Resume.** The register ([PendingJournal]) says which row belongs to which id. A row is only trusted when it still exists, is still
 * pending, is ours and was meant for a file of this size; then the transfer continues after the last whole MiB of what is really in the
 * file (`have` is rounded DOWN: the last block may be torn, and writing it again is cheaper than checking it).
 *
 * **Nothing this class logs contains a name, an id, a folder or a URI** (`QuicFileReceiverTest` checks): counts and fixed words only.
 * Plain Kotlin, no Android types: the MediaStore is behind [PendingStore].
 */
class QuicFileReceiver(
  private val store: PendingStore,
  private val journal: PendingJournal,
  /** Free bytes on the volume Downloads lives on. */
  private val freeBytes: () -> Long,
  private val now: () -> Long,
  /** `Download/Link to Mac[/<dir>]` for an untrusted `dir` (the production value sanitises it). */
  private val relativePath: (String?) -> String,
  /** The final file name for an untrusted name (production: `FileSink.sanitize`). */
  private val sanitizeName: (String?, String) -> String,
  private val log: (String) -> Unit,
) : WsBridge {
  /** The WebSocket inbox, so an offer can take over what it half-received (stage 2.7). Set once by the service. */
  @Volatile var wsPartials: WsPartialSource? = null

  /** The list [partials] returns may have changed (stage 2.9). Called while this object is locked: only pass the word on. */
  @Volatile var onPartialsChanged: (() -> Unit)? = null

  sealed class Offer {
    /** Write the body after the first [have] bytes of [fd] (an open, detached descriptor: the core owns it from here on). */
    data class Accept(val have: Long, val fd: Int) : Offer()

    data class Refuse(val code: WireError) : Offer()
  }

  sealed class Written {
    /** The file is in its final place, visible as [uri]. */
    data class Ok(val uri: String, val header: Header) : Written()

    data class Failed(val code: WireError) : Written()
  }

  private class Active(val id: String, val row: Long, val header: Header)

  private val active = HashMap<Long, Active>()

  /** Ids a WebSocket transfer is continuing in right now (stage 2.7): refused to QUIC (`busy`), skipped by the janitor and the list. */
  private val wsActive = HashSet<String>()

  /** Decides on a header the Mac sent under [key] (the core's number for that stream). Never throws: a failing MediaStore is a `write` refusal. */
  @Synchronized
  fun offer(key: Long, header: Header): Offer {
    var row: Long? = null
    var created = false
    var fd: Int? = null
    try {
      if (!QuicFileStream.isId(header.id)) return refused(WireError.BAD_ID, "bad id")
      if (active.size >= MAX_ACTIVE) return refused(WireError.TOO_MANY, "too many at once")
      if (active.values.any { it.id == header.id } || header.id in wsActive) return refused(WireError.BUSY, "already running")

      // Stage 2.7: a half-received WebSocket transfer of this id is taken over (copied into a pending row, cut at the last whole chunk);
      // one that is still being written right now is not ours to take. A QUIC partial that already exists is the better one.
      var entry = journal.get(header.id)
      when (val released = wsPartials?.release(header.id) ?: WsRelease.None) {
        WsRelease.None -> Unit
        WsRelease.Busy -> return refused(WireError.BUSY, "a WebSocket transfer is running")
        is WsRelease.Released -> if (entry == null) entry = adoptWs(header, released) else released.file.delete()
      }

      var have = 0L
      var startedMs = now()
      if (entry != null) {
        val info = store.inspect(entry.row)
        val usable = info != null && info.pending && info.ours && entry.size == header.size
        val length = if (usable) store.length(entry.row) else null
        if (usable && length != null && length <= header.size) {
          row = entry.row
          have = length / BLOCK * BLOCK
          startedMs = entry.startedMs
        } else {
          // Only a row that is positively ours and still pending is ours to throw away; a finished or foreign one is nobody's business here.
          if (info != null && info.pending && info.ours) store.delete(entry.row)
          journal.remove(header.id)
          log("quic file: an old partial was not usable")
        }
      }

      if (freeBytes() < (header.size - have) + SPACE_MARGIN) return refused(WireError.SPACE, "not enough space")

      val displayName = sanitizeName(header.name, header.mime)
      if (row == null) {
        row = store.create(displayName, header.mime, relativePath(header.dir))
        if (row == null) return refused(WireError.WRITE, "could not create the file")
        created = true
      }
      fd = store.openRw(row)
      if (fd == null) {
        if (created) store.delete(row)
        return refused(WireError.WRITE, "could not open the file")
      }
      if (!journal.put(PendingJournal.Entry(header.id, row, displayName, header.dir, header.size, startedMs, now()))) {
        log("quic file: the register could not be written")
      }
      active[key] = Active(header.id, row, header)
      onPartialsChanged?.invoke()
      log("quic file: accepted, ${header.size} B, resume at $have")
      return Offer.Accept(have, fd)
    } catch (e: Exception) {
      log("quic file: refused (${e.javaClass.simpleName})")
      fd?.let { runCatching { store.closeFd(it) } }
      if (created) row?.let { runCatching { store.delete(it) } }
      active.remove(key)
      return Offer.Refuse(WireError.WRITE)
    }
  }

  /**
   * Every byte of [key] is in the file. Publishes it (`IS_PENDING=0`) and forgets it; only a [Written.Ok] may become the Mac's `ok`. A file of
   * the wrong length or a publish that fails keeps the row and the register entry: the Mac is told `write` and can resume.
   */
  @Synchronized
  fun written(key: Long): Written {
    val a = active.remove(key) ?: return Written.Failed(WireError.WRITE)
    onPartialsChanged?.invoke()
    return try {
      val length = store.length(a.row)
      if (length != a.header.size) {
        log("quic file: the file is $length B, not ${a.header.size} B")
        journal.touch(a.id, now())
        return Written.Failed(WireError.WRITE)
      }
      if (!store.publish(a.row)) {
        log("quic file: publishing failed")
        journal.touch(a.id, now())
        return Written.Failed(WireError.WRITE)
      }
      journal.remove(a.id)
      log("quic file: published, ${a.header.size} B")
      Written.Ok(store.uri(a.row), a.header)
    } catch (e: Exception) {
      log("quic file: finishing failed (${e.javaClass.simpleName})")
      Written.Failed(WireError.WRITE)
    }
  }

  /**
   * Copies what a WebSocket transfer had in a row ([CrossResume.bytes] of its chunks, never more than the file) into a new pending row and
   * registers it, so the offer that follows finds an ordinary QUIC partial. The WebSocket file is deleted either way. Null when it could not
   * be done (no space, no row): the transfer then starts from the beginning.
   */
  private fun adoptWs(header: Header, released: WsRelease.Released): PendingJournal.Entry? {
    var row: Long? = null
    try {
      val bytes = minOf(CrossResume.bytes(released.chunks), header.size)
      if (bytes <= 0L || freeBytes() < bytes + SPACE_MARGIN) return null
      val displayName = sanitizeName(header.name, header.mime)
      row = store.create(displayName, header.mime, relativePath(header.dir)) ?: return null
      val writer = store.openWriter(row) ?: return null.also { store.delete(row) }
      var copied = 0L
      try {
        released.file.inputStream().use { input ->
          val buffer = ByteArray(BLOCK.toInt())
          while (copied < bytes) {
            val n = input.read(buffer, 0, minOf(buffer.size.toLong(), bytes - copied).toInt())
            if (n <= 0) break
            writer.write(copied, buffer, n)
            copied += n
          }
        }
      } finally {
        writer.close()
      }
      if (copied != bytes) {
        store.delete(row)
        return null
      }
      val entry = PendingJournal.Entry(header.id, row, displayName, header.dir, header.size, now(), now())
      if (!journal.put(entry)) log("quic file: the register could not be written")
      log("quic file: took over a WebSocket partial")
      return entry
    } catch (e: Exception) {
      log("quic file: taking over a WebSocket partial failed (${e.javaClass.simpleName})")
      row?.let { runCatching { store.delete(it) } }
      return null
    } finally {
      released.file.delete()
    }
  }

  @Synchronized
  override fun claimForWs(id: String, count: Int): WsContinuation? {
    return try {
      if (!ID.matches(id) || id in wsActive || active.values.any { it.id == id }) return null
      val entry = journal.get(id) ?: return null
      if (now() - entry.lastMs > STALE_MS) return null
      val info = store.inspect(entry.row) ?: return null
      if (!info.pending || !info.ours) return null
      val length = store.length(entry.row) ?: return null
      if (length > entry.size) return null
      val writer = store.openWriter(entry.row) ?: return null
      wsActive += id
      onPartialsChanged?.invoke()
      journal.touch(id, now())
      WsContinuation(maxOf(0, minOf(CrossResume.chunks(length), count - 1)), writer)
    } catch (e: Exception) {
      log("quic file: continuing over the WebSocket path failed (${e.javaClass.simpleName})")
      null
    }
  }

  @Synchronized
  override fun publishFromWs(id: String): String? {
    return try {
      val entry = journal.get(id) ?: return null
      val length = store.length(entry.row)
      if (length != entry.size) {
        log("quic file: the file is $length B, not ${entry.size} B")
        return null
      }
      if (!store.publish(entry.row)) {
        log("quic file: publishing failed")
        return null
      }
      journal.remove(id)
      log("quic file: published over the WebSocket path, ${entry.size} B")
      store.uri(entry.row)
    } catch (e: Exception) {
      log("quic file: finishing failed (${e.javaClass.simpleName})")
      null
    } finally {
      wsActive.remove(id)
      onPartialsChanged?.invoke()
    }
  }

  @Synchronized
  override fun wsDone(id: String) {
    wsActive.remove(id)
    journal.touch(id, now())
    onPartialsChanged?.invoke()
  }

  /** The keys of the transfers running now. */
  @Synchronized
  fun running(): List<Long> = active.keys.toList()

  /** The header of a running transfer, or null. */
  @Synchronized
  fun header(key: Long): Header? = active[key]?.header

  /**
   * [key] ended without [written]. Its row stays for a resume (its register entry only gets a fresh time) and the janitor runs, because an
   * abandoned row should not wait for the next start. Returns the header, or null when this key was not running (so a second report is nothing).
   */
  @Synchronized
  fun failed(key: Long): Header? {
    val a = active.remove(key) ?: return null
    journal.touch(a.id, now())
    runCatching { sweepLocked() }
    onPartialsChanged?.invoke()
    return a.header
  }

  /** The core never took the descriptor of [key] (no session any more): close it ourselves and end the transfer. */
  @Synchronized
  fun abandon(key: Long, fd: Int): Header? {
    runCatching { store.closeFd(fd) }
    return failed(key)
  }

  /**
   * The janitor (stage 0.10 findings 88–90: MediaStore's own expiry cannot be set on this device, so a forgotten pending row would sit there for
   * seven days). Deletes only OUR pending rows under our folder that are not running: ones in the register that have been quiet for more than
   * six hours, and ones that are not in the register at all but were added more than an hour ago (a younger one may be a WebSocket save that is
   * still in progress). Register entries whose row is gone go too. Anybody else's rows and every finished file are never touched.
   */
  @Synchronized
  fun sweep() {
    try {
      sweepLocked()
    } catch (e: Exception) {
      log("quic file: the janitor failed (${e.javaClass.simpleName})")
    }
  }

  private fun sweepLocked() {
    val nowMs = now()
    val running = active.values.map { it.row }.toSet() + wsActive.mapNotNull { journal.get(it)?.row }
    val rows = store.ownPending()
    val known = journal.all().associateBy { it.row }
    var deleted = 0
    for (r in rows) {
      if (r.id in running) continue
      val entry = known[r.id]
      val stale = if (entry != null) nowMs - entry.lastMs > STALE_MS else nowMs - r.addedSec * 1000 > ORPHAN_GRACE_MS
      if (!stale) continue
      store.delete(r.id)
      if (entry != null) journal.remove(entry.id)
      deleted++
    }
    val live = rows.map { it.id }.toSet()
    for (entry in journal.all()) {
      if (entry.row !in live && entry.row !in running) journal.remove(entry.id)
    }
    if (deleted > 0) log("quic file: the janitor removed $deleted abandoned partial(s)")
  }

  /** A half-received file that can still be resumed (stage 2.6). */
  data class Partial(
    val id: String,
    val name: String,
    val dir: String?,
    /** What the file really holds now (read from the descriptor, never from the SIZE column). */
    val bytesHeld: Long,
    /** The size the Mac announced. */
    val total: Long,
    /** The last time the transfer did anything. */
    val lastMs: Long,
  )

  /**
   * The partials a restart left behind, rebuilt from the register (stage 2.6; run after [sweep] at service start). A register entry is listed
   * only when its id is eight lower-case hex digits, its transfer is not running, it has not been quiet for more than [STALE_MS] (exactly that
   * long is still kept) and its row still exists, is still pending and is ours; anything else is left out here ([sweep] deletes the stale
   * ones and the entries whose row is gone). Newest first, the same time by id. Nothing is deleted here and nothing is logged.
   */
  @Synchronized
  fun partials(): List<Partial> {
    return try {
      val nowMs = now()
      val running = active.values.map { it.row }.toSet()
      val out = ArrayList<Partial>()
      for (entry in journal.all()) {
        if (!ID.matches(entry.id) || entry.row in running || entry.id in wsActive || nowMs - entry.lastMs > STALE_MS) continue
        val row = store.inspect(entry.row) ?: continue
        if (!row.pending || !row.ours) continue
        val held = store.length(entry.row) ?: continue
        out += Partial(entry.id, entry.name, entry.dir, held, entry.size, entry.lastMs)
      }
      out.sortedWith(compareByDescending<Partial> { it.lastMs }.thenBy { it.id })
    } catch (e: Exception) {
      log("quic file: listing the partials failed (${e.javaClass.simpleName})")
      emptyList()
    }
  }

  /**
   * Deletes the partial of [id] because the user asked (stage 2.9). False when there is none or a transfer is writing it right now, over QUIC
   * or over the WebSocket path. Only a row that is still pending and ours is deleted; a register entry without one just goes.
   */
  @Synchronized
  fun discard(id: String): Boolean {
    return try {
      if (!ID.matches(id) || id in wsActive || active.values.any { it.id == id }) return false
      val entry = journal.get(id) ?: return false
      val row = store.inspect(entry.row)
      if (row != null && row.pending && row.ours) store.delete(entry.row)
      journal.remove(id)
      log("quic file: a partial was removed by the user")
      onPartialsChanged?.invoke()
      true
    } catch (e: Exception) {
      log("quic file: removing a partial failed (${e.javaClass.simpleName})")
      false
    }
  }

  private fun refused(code: WireError, why: String): Offer {
    log("quic file: refused ($why)")
    return Offer.Refuse(code)
  }

  companion object {
    private val ID = Regex("^[0-9a-f]{8}$")

    /** Resume is rounded down to this: the last block of an interrupted write may be torn. */
    const val BLOCK = 1024L * 1024

    /** Kept free on top of what the file still needs (0.10: writing 10 GiB took exactly 10.7 GB of free space, no hidden overhead). */
    const val SPACE_MARGIN = 64L * 1024 * 1024

    /** Transfers that may run at once. */
    const val MAX_ACTIVE = 2

    /** A partial whose transfer has been quiet this long is deleted (the QUIC half-file lifetime of stage 2.6). */
    const val STALE_MS = 6L * 60 * 60 * 1000

    /** A pending row that is not in the register must be at least this old before the janitor believes nobody is writing it. */
    const val ORPHAN_GRACE_MS = 60L * 60 * 1000
  }
}
