package expo.modules.selfadb.quic

import expo.modules.selfadb.quic.QuicFileStream.Header
import expo.modules.selfadb.quic.QuicFileStream.WireError
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/** What the sender needs from the session: [QuicManager] in the app, a fake in the JVM tests. */
interface FileOut {
  /** Blocks until a QUIC session is open (asking the Mac for one when there is none), at most [timeoutMs]. False = there is none. */
  fun ensureFileSession(timeoutMs: Long): Boolean

  /** Hands [fd] (detached) to the core. See [SendStart] for who closes it afterwards. */
  fun sendFile(key: Long, header: Header, fd: Int): SendStart

  fun cancelFile(key: Long): Boolean
}

/** The core's reports about files this side sends, forwarded by the manager (on the client's thread: keep it quick). */
interface QuicFileOutEvents {
  fun onFileProgress(key: Long, done: Long)
  fun onFileSent(key: Long, kind: Int, have: Long, ms: Long, code: Int)
}

/**
 * Sends one file to the Mac over QUIC (stage 2.5), blocking the calling worker thread until the Mac has said the file is in its final place
 * (or it could not be). The caller is the one that already runs a batch one file after another, so this is a drop-in for the WebSocket chunk
 * loop: same thread, same cancel flag, same progress callback, same result sentences.
 *
 * Pure (no Android types, no logging of anything that names a file): the descriptor comes from [openFd] and is closed through [closeFd] only
 * when it never reached the core.
 */
class QuicFileSender(
  private val out: FileOut,
  private val closeFd: (Int) -> Unit,
  private val log: (String) -> Unit,
) : QuicFileOutEvents {
  sealed class Outcome {
    /** The Mac said the file is in its final place. [have] = bytes it already held (a resume). */
    data class Delivered(val have: Long, val ms: Long) : Outcome()

    /** The Mac said no; [code] is null for a code this version does not know. */
    data class Refused(val code: WireError?) : Outcome()
    object Cancelled : Outcome()

    /** The stream or the link broke (or the file ran short): the Mac keeps what it got and sending again resumes. */
    object Broke : Outcome()

    /** The file could not be opened (the source is gone or its grant ran out). */
    object Unreadable : Outcome()

    /** There is no session and none could be made in time: the caller decides what else to try. */
    object NoSession : Outcome()
  }

  private class Pending {
    val finished = CountDownLatch(1)
    @Volatile var done = 0L
    @Volatile var outcome: Outcome = Outcome.Broke
  }

  private val keys = AtomicLong(0)
  private val pending = ConcurrentHashMap<Long, Pending>()

  /**
   * Sends one file. [onProgress] gets the bytes taken from the source so far (at most every [POLL_MS], on THIS thread) and the final size
   * is NOT reported through it: a returned [Outcome.Delivered] is the only completion. [isCancelled] is polled while waiting.
   */
  fun send(header: Header, openFd: () -> Int, isCancelled: () -> Boolean, onProgress: (Long) -> Unit, sessionWaitMs: Long = SESSION_WAIT_MS): Outcome {
    if (isCancelled()) return Outcome.Cancelled
    if (!out.ensureFileSession(sessionWaitMs)) return Outcome.NoSession
    if (isCancelled()) return Outcome.Cancelled
    val fd = try {
      openFd()
    } catch (e: java.io.IOException) {
      return Outcome.Unreadable
    } catch (e: SecurityException) {
      return Outcome.Unreadable
    }
    val key = keys.incrementAndGet()
    val wait = Pending()
    pending[key] = wait // before the core can answer
    try {
      when (out.sendFile(key, header, fd)) {
        SendStart.STARTED -> Unit
        SendStart.CLOSED -> return Outcome.NoSession
        SendStart.NOT_REACHED -> {
          closeFd(fd)
          return Outcome.NoSession
        }
      }
      var cancelSent = false
      var reported = -1L
      while (!wait.finished.await(POLL_MS, TimeUnit.MILLISECONDS)) {
        val done = wait.done
        if (done != reported) {
          reported = done
          onProgress(done)
        }
        if (!cancelSent && isCancelled()) {
          cancelSent = true
          out.cancelFile(key)
        }
      }
      log("quic file send: ${wait.outcome.logWord}")
      return wait.outcome
    } finally {
      pending.remove(key)
    }
  }

  override fun onFileProgress(key: Long, done: Long) {
    pending[key]?.let { if (done > it.done) it.done = done }
  }

  override fun onFileSent(key: Long, kind: Int, have: Long, ms: Long, code: Int) {
    val wait = pending[key] ?: return
    wait.outcome = when (kind) {
      0 -> Outcome.Delivered(have, ms)
      1 -> Outcome.Refused(WireError.fromNumber(code))
      2 -> Outcome.Cancelled
      else -> Outcome.Broke
    }
    wait.finished.countDown()
  }

  private val Outcome.logWord: String
    get() = when (this) {
      is Outcome.Delivered -> "delivered have=$have"
      is Outcome.Refused -> "refused ${code?.wire ?: "unknown"}"
      Outcome.Cancelled -> "cancelled"
      Outcome.Broke -> "broke"
      Outcome.Unreadable -> "unreadable"
      Outcome.NoSession -> "no session"
    }

  companion object {
    /** How long a send waits for a session to open (plan 2.5, item 6). */
    const val SESSION_WAIT_MS = 10_000L

    /** How often the waiting thread looks at progress and the cancel flag. */
    const val POLL_MS = 200L

    /** A raw-byte count as the "chunks sent" number the notification and the Files screen already show (640 KiB chunks), never past [count]. */
    fun chunksFor(done: Long, count: Int, chunkBytes: Int): Int = (done / chunkBytes).coerceIn(0L, count.toLong()).toInt()
  }
}
