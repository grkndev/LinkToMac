package expo.modules.selfadb.quic

import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.provider.MediaStore

/**
 * The MediaStore as [QuicFileReceiver] needs it (stage 2.3): pending rows under Downloads, written through an `"rw"` descriptor. The
 * interface keeps the receiver's rules testable on the JVM; [MediaStorePendingStore] is the real one (adapted from the stage 0.10 spike,
 * which measured every call below on the target phone).
 */
interface PendingStore {
  /** A row as the receiver sees it. [addedSec] is `DATE_ADDED`. */
  data class Row(val id: Long, val pending: Boolean, val ours: Boolean, val addedSec: Long)

  /** A new row with `IS_PENDING=1` under [relativePath], or null. */
  fun create(name: String, mime: String, relativePath: String): Long?

  /** The row, or null when it does not exist (any more). */
  fun inspect(row: Long): Row?

  /** What the file really holds right now (from the descriptor, never from the SIZE column, which can be stale), or null. */
  fun length(row: Long): Long?

  /** A read-write descriptor, DETACHED (the caller owns the number and must close it or hand it on), or null. */
  fun openRw(row: Long): Int?

  fun closeFd(fd: Int)

  /** `IS_PENDING=0`: the file becomes visible. */
  fun publish(row: Long): Boolean

  fun uri(row: Long): String

  fun delete(row: Long): Boolean

  /** Our pending rows under `Download/Link to Mac%`: the janitor's candidates. */
  fun ownPending(): List<Row>

  /** The row opened for writing at any offset from plain Kotlin (stage 2.7: the WebSocket path writing into a QUIC partial, and a WebSocket
   *  partial being copied into a new row); null when it cannot be opened. */
  fun openWriter(row: Long): PendingWriter?
}

/** One open pending row. Writes land at [offset]; the file is never shortened (the surplus of a resume is overwritten by what arrives). */
interface PendingWriter : java.io.Closeable {
  fun write(offset: Long, bytes: ByteArray, length: Int = bytes.size)

  /** What the file really holds right now. */
  fun length(): Long
}

class MediaStorePendingStore(private val ctx: Context) : PendingStore {
  private val resolver: ContentResolver = ctx.contentResolver
  private val collection: Uri = MediaStore.Downloads.EXTERNAL_CONTENT_URI

  override fun create(name: String, mime: String, relativePath: String): Long? {
    val values = ContentValues().apply {
      put(MediaStore.Downloads.DISPLAY_NAME, name)
      put(MediaStore.Downloads.MIME_TYPE, mime)
      put(MediaStore.Downloads.RELATIVE_PATH, relativePath)
      put(MediaStore.Downloads.IS_PENDING, 1)
    }
    return resolver.insert(collection, values)?.let { ContentUris.parseId(it) }
  }

  override fun inspect(row: Long): PendingStore.Row? = query("${MediaStore.MediaColumns._ID}=?", arrayOf(row.toString())).firstOrNull()

  override fun length(row: Long): Long? = resolver.openFileDescriptor(rowUri(row), "r")?.use { it.statSize }

  override fun openRw(row: Long): Int? = resolver.openFileDescriptor(rowUri(row), "rw")?.detachFd()

  override fun closeFd(fd: Int) {
    ParcelFileDescriptor.adoptFd(fd).close()
  }

  override fun publish(row: Long): Boolean {
    val values = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
    return resolver.update(rowUri(row), values, null, null) > 0
  }

  override fun uri(row: Long): String = rowUri(row).toString()

  override fun delete(row: Long): Boolean = resolver.delete(rowUri(row), null, null) > 0

  override fun ownPending(): List<PendingStore.Row> = query(
    "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ? AND ${MediaStore.MediaColumns.IS_PENDING}=1 AND ${MediaStore.MediaColumns.OWNER_PACKAGE_NAME}=?",
    arrayOf("Download/Link to Mac%", ctx.packageName),
  )

  override fun openWriter(row: Long): PendingWriter? {
    val pfd = resolver.openFileDescriptor(rowUri(row), "rw") ?: return null
    val channel = java.io.FileOutputStream(pfd.fileDescriptor).channel
    return object : PendingWriter {
      override fun write(offset: Long, bytes: ByteArray, length: Int) {
        val buffer = java.nio.ByteBuffer.wrap(bytes, 0, length)
        var at = offset
        while (buffer.hasRemaining()) at += channel.write(buffer, at)
      }

      override fun length(): Long = channel.size()

      override fun close() {
        runCatching { channel.close() }
        runCatching { pfd.close() }
      }
    }
  }

  private fun rowUri(row: Long): Uri = ContentUris.withAppendedId(collection, row)

  /** Pending rows are hidden from ordinary queries: `QUERY_ARG_MATCH_PENDING` includes them. */
  private fun query(selection: String, args: Array<String>): List<PendingStore.Row> {
    val bundle = Bundle().apply {
      putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
      putString(ContentResolver.QUERY_ARG_SQL_SELECTION, selection)
      putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, args)
    }
    val projection = arrayOf(
      MediaStore.MediaColumns._ID,
      MediaStore.MediaColumns.IS_PENDING,
      MediaStore.MediaColumns.OWNER_PACKAGE_NAME,
      MediaStore.MediaColumns.DATE_ADDED,
    )
    val out = ArrayList<PendingStore.Row>()
    resolver.query(collection, projection, bundle, null)?.use { c ->
      while (c.moveToNext()) {
        out += PendingStore.Row(c.getLong(0), c.getInt(1) == 1, c.getString(2) == ctx.packageName, c.getLong(3))
      }
    }
    return out
  }
}
