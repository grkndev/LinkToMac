package expo.modules.selfadb.quic

import expo.modules.selfadb.quic.QuicFileStream.Header
import expo.modules.selfadb.quic.QuicFileStream.WireError
import java.util.concurrent.Executor

/** What happened to an answer given to the Rust core. */
enum class FileAnswer {
  /** The core received it and the transfer was waiting for it. */
  DELIVERED,

  /** The core received it but nobody waited any more (it timed out): it has already closed the descriptor. */
  LATE,

  /** It never reached the core (no session): a descriptor in it is still the caller's to close. */
  NO_LINK,
}

/** The way back to the core: the host's answers to an offer and to a finished file. */
interface FileLink {
  /** [err] 0 = accept ([fd] is the file, [have] the bytes it holds); else a [WireError] number and [fd] -1. */
  fun decide(key: Long, have: Long, fd: Int, err: Int): FileAnswer

  /** [err] 0 = the file is in its final place. False when the core no longer waits. */
  fun finish(key: Long, err: Int): Boolean

  /** Stops a file being received (stage 2.9); it then ends as [QuicFileEvents.onFileFailed] with `cancelled`. False = nothing to stop. */
  fun cancel(key: Long): Boolean
}

/**
 * Glue between the Rust client's file events and [QuicFileReceiver] (stage 2.3). The events arrive on the client's own thread and must not
 * block it (a MediaStore call can take tens of milliseconds), so every one is handed to [executor] — one thread, so two events never overlap.
 * Whatever the receiver decides goes back through [link]; the app hears about a finished or a failed file through [listener].
 *
 * Nothing here throws into the client's thread, and nothing it logs names a file.
 */
class QuicFileInbound(
  private val receiver: QuicFileReceiver,
  private val link: FileLink,
  private val executor: Executor,
  private val listener: Listener,
  private val log: (String) -> Unit,
) : QuicFileEvents {
  interface Listener {
    /** The file is complete and visible as [uri]. */
    fun onSaved(uri: String, header: Header)

    /** A transfer ended without a file: [code] is what the Mac was told, or null when the link broke (a resume is possible). */
    fun onFailed(header: Header, code: WireError?)

    /** How many bytes of a running file are here (stage 2.9), an earlier attempt's included. */
    fun onProgress(header: Header, done: Long)
  }

  override fun onFileOffer(key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long) {
    guarded { handleOffer(key, Header(dir, id, mime, mtime, name, size)) }
  }

  override fun onFileWritten(key: Long) {
    guarded { handleWritten(key) }
  }

  override fun onFileFailed(key: Long, code: Int) {
    guarded {
      val header = receiver.failed(key) ?: return@guarded
      listener.onFailed(header, WireError.fromNumber(code))
    }
  }

  override fun onFileReceiveProgress(key: Long, done: Long) {
    guarded { receiver.header(key)?.let { listener.onProgress(it, done) } }
  }

  /** The person here stopped it: every file arriving now ends as `cancelled`, and what arrived is kept for a resume. */
  fun cancelAll() {
    guarded { receiver.running().forEach { link.cancel(it) } }
  }

  private fun handleOffer(key: Long, header: Header) {
    when (val offer = receiver.offer(key, header)) {
      is QuicFileReceiver.Offer.Refuse -> link.decide(key, 0, -1, offer.code.number)
      is QuicFileReceiver.Offer.Accept -> when (link.decide(key, offer.have, offer.fd, 0)) {
        FileAnswer.DELIVERED, FileAnswer.LATE -> Unit // a late answer ends in the core's own `FileFailed`, handled above
        FileAnswer.NO_LINK -> receiver.abandon(key, offer.fd)?.let { listener.onFailed(it, null) }
      }
    }
  }

  private fun handleWritten(key: Long) {
    val header = receiver.header(key)
    when (val result = receiver.written(key)) {
      is QuicFileReceiver.Written.Ok -> {
        // Published first (inside `written`), only then does the Mac hear `ok`. If the core no longer waits the Mac heard `write` while the
        // file is in place: it will send it again and it arrives as a second copy — rare (a 30 s window) and harmless.
        if (!link.finish(key, 0)) log("quic file: the finish came too late")
        listener.onSaved(result.uri, result.header)
      }
      is QuicFileReceiver.Written.Failed -> {
        link.finish(key, result.code.number)
        if (header != null) listener.onFailed(header, result.code)
      }
    }
  }

  private fun guarded(work: () -> Unit) {
    executor.execute {
      try {
        work()
      } catch (e: Exception) {
        log("quic file: an event failed (${e.javaClass.simpleName})")
      }
    }
  }
}
