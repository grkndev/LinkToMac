package expo.modules.selfadb.quic

import java.nio.ByteBuffer

/**
 * Loader and thin JNI facade for the Rust QUIC core (`mobile/native-src/quic-core`, built into
 * `libquic_core.so` by `build-so.sh`).
 *
 * **Loading is guarded on purpose.** The `.so` only exists for arm64-v8a and is not committed, so an
 * x86_64 emulator, or a build made without running `build-so.sh`, has no library. That must degrade to
 * "QUIC unavailable" ([isAvailable] == false), never to an `UnsatisfiedLinkError` that kills the app.
 *
 * Deliberately pure (no `ClipBus`, no Android types) so it can be unit-tested on the JVM, where the
 * library is never present. It never carries user data: only static strings and an exception class name.
 */
/**
 * The error codes of the Rust client (`error.rs`). The numbers cross the JNI boundary and the names go to logs: both are pinned by
 * `QuicErrorTest` and by `tests/params.rs` on the Rust side. A code never carries data.
 */
enum class QuicError(val code: Int) {
  FpMismatch(1), TokenRejected(2), Timeout(3), LinkLost(4), Protocol(5), Internal(6), NoCredit(7);

  companion object {
    fun fromCode(code: Int): QuicError? = entries.firstOrNull { it.code == code }
  }
}

/**
 * What the Rust client reports, called on the client's own thread in order. An implementation must hand the work to its own executor
 * and return at once. The method names and signatures are looked up by name from Rust (`jni_api.rs`): rename them in both places.
 */
interface QuicEvents {
  fun onConnected()

  /** [code] is a [QuicError] number. Nothing but `onClosed` can follow. */
  fun onFailed(code: Int)
  fun onSessionLine(line: String)
  fun onPeerEnded()
  fun onDatagram(bytes: ByteArray)

  /** [channel] is a [QuicChannel] type id. */
  fun onUniStream(id: Long, channel: Int)
  fun onStreamData(id: Long, bytes: ByteArray, fin: Boolean)
  /** (stage 3.4) Ask the encoder for a key frame: the Mac wants one, or frames were left out ([leftOut] since the start). */
  fun onKeyFrameWanted(leftOut: Long) {}

  /** (stage 3.5) How the encoder should work from now on: as much as the link carries within what [QuicCore.limitVideo] allows. */
  fun onEncodeAs(kbps: Int, fps: Int, maxRes: Int) {}

  fun onStats(rttMs: Long, cwnd: Long, lostPackets: Long, congestionEvents: Long)

  /** 0 = ended cleanly (by us or the peer), otherwise a [QuicError] number (a lost connection is `LinkLost`). */
  fun onClosed(code: Int)
}

/**
 * The file streams the Mac starts (stage 2.3), called on the client's own thread like [QuicEvents] (hand the work over and return at once).
 * The Rust side calls these by name on the same `events` object it was given at connect, so the host implements both interfaces.
 */
interface QuicFileEvents {
  /** A valid file header arrived; answer through [QuicCore.fileDecide] (within 10 s, else the Mac hears `busy`). [dir] is null for a loose file. */
  fun onFileOffer(key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long)

  /** Every byte of that offer is in the file and synced; answer through [QuicCore.fileFinish] (within 30 s, else the Mac hears `write`). */
  fun onFileWritten(key: Long)

  /** The offer ended without [onFileWritten]: [code] is a [QuicFileStream.WireError] number the Mac was sent, or 0 when the stream or link broke. */
  fun onFileFailed(key: Long, code: Int)

  /** (stage 2.9) How many bytes of that offer we hold, an earlier attempt's included: at most four times a second. */
  fun onFileReceiveProgress(key: Long, done: Long) {}

  /**
   * DEBUG AID (stage 2.4): the verdict of [QuicCore.sendTestFile]. [ok] = the Mac said the file is in its final place; [have] = the bytes it
   * already held (a resume); [ms] = the whole transfer; [code] = a [QuicFileStream.WireError] number the Mac refused with, else 0 (a success or a
   * stream that broke). Has a body so the receivers of the file events that never send (the inbound glue, test doubles) need not implement it.
   */
  fun onTestFileSent(ok: Boolean, have: Long, ms: Long, code: Int) {}

  /** (stage 2.5) How far the file sent under [key] has come: bytes taken from the source, a resume's skipped bytes included. Not delivery. */
  fun onFileProgress(key: Long, done: Long) {}

  /**
   * (stage 2.5) The send under [key] is over; **every [QuicCore.sendFile] that started ends with exactly one of these, before `onClosed`**.
   * [kind]: 0 = delivered ([have] = what the Mac already held, [ms] = the whole transfer), 1 = the Mac refused ([code] is a
   * [QuicFileStream.WireError] number), 2 = cancelled, 3 = the stream or link broke (or the file ran short).
   */
  fun onFileSent(key: Long, kind: Int, have: Long, ms: Long, code: Int) {}
}

/** Where [QuicCore.sendFile] left the descriptor it was given. */
enum class SendStart {
  /** The core took it: progress and exactly one verdict follow. */
  STARTED,

  /** The core refused to start and has already closed the descriptor: the caller must NOT close it again. */
  CLOSED,

  /** It never reached the core (no library, a stale one, no session): the descriptor is still the caller's to close. */
  NOT_REACHED,
}

/** Why [QuicCore.connect] did not start a client (the Rust side validated what Kotlin handed over). */
enum class ConnectRefusal { Host, Port, Fingerprint, Token, Internal, Unavailable }

sealed class ConnectResult {
  data class Started(val handle: Long) : ConnectResult()
  data class Refused(val reason: ConnectRefusal) : ConnectResult()
}

object QuicCore {
  /** Simple class name of the failure that made the library unavailable (e.g. `UnsatisfiedLinkError`), else null. */
  @Volatile
  var loadFailure: String? = null
    private set

  private val loaded: Boolean by lazy {
    try {
      System.loadLibrary("quic_core")
      true
    } catch (e: UnsatisfiedLinkError) {
      loadFailure = e.javaClass.simpleName
      false
    } catch (e: SecurityException) {
      loadFailure = e.javaClass.simpleName
      false
    }
  }

  /** True when `libquic_core.so` is present for this device's ABI and loaded. */
  fun isAvailable(): Boolean = loaded

  /** `"pong quic-core <version> quinn <version>"`, or null when the library is unavailable. */
  fun ping(): String? = callNative { nativePing() }

  /** `"probe ok"` or `"error: <static reason>"`, or null when the library is unavailable. */
  fun probe(): String? = callNative { nativeProbe() }

  /**
   * Starts a client toward `host:port` (an IP literal; the Mac's LAN address, held in memory only) pinned to the certificate fingerprint
   * [fpHex] and presenting [tokB64]. Returns at once; the outcome arrives as [QuicEvents.onConnected] or [QuicEvents.onFailed].
   */
  fun connect(host: String, port: Int, fpHex: String, tokB64: String, events: QuicEvents): ConnectResult {
    if (!isAvailable()) return ConnectResult.Refused(ConnectRefusal.Unavailable)
    val handle = guarded(-5L) { nativeConnect(host, port, fpHex, tokB64, events) }
    return if (handle > 0) {
      ConnectResult.Started(handle)
    } else {
      ConnectResult.Refused(
        when (handle) {
          -1L -> ConnectRefusal.Host
          -2L -> ConnectRefusal.Port
          -3L -> ConnectRefusal.Fingerprint
          -4L -> ConnectRefusal.Token
          else -> ConnectRefusal.Internal
        },
      )
    }
  }

  /** A line on the session stream (the newline is added). False when it could not be queued. */
  fun sessionWrite(handle: Long, line: String): Boolean = guarded(false) { nativeSessionWrite(handle, line) }

  fun sendDatagram(handle: Long, bytes: ByteArray): Boolean = guarded(false) { nativeSendDatagram(handle, bytes) }

  /** Opens a unidirectional stream of [channel]: its id (> 0), or null. May wait up to 2 s (the peer can be out of stream credit). */
  fun openUni(handle: Long, channel: QuicChannel): Long? = guarded(-1L) { nativeOpenUni(handle, channel.typeId.toInt()) }.takeIf { it > 0 }

  fun streamWrite(handle: Long, id: Long, bytes: ByteArray): Boolean = guarded(false) { nativeStreamWrite(handle, id, bytes) }

  fun streamFinish(handle: Long, id: Long): Boolean = guarded(false) { nativeStreamFinish(handle, id) }

  /**
   * (stage 3.4) Sends one encoded frame (what lies between the buffer's position and limit) on a stream of its own. [config] for a key frame and only
   * then. Returns at once; when the link does not keep up the core leaves frames out and asks for a key frame. [data] must be a direct buffer, which
   * is what an encoder hands out. False = not taken: no session, or nothing that can be a frame.
   */
  fun sendFrame(handle: Long, channel: QuicChannel, data: ByteBuffer, ptsUs: Long, config: EncoderConfig?): Boolean = guarded(false) {
    nativeSendFrame(
      handle, channel.typeId.toInt(), data, data.position(), data.remaining(), ptsUs, config?.codec?.let(::codecNumber) ?: 0, config?.width ?: 0, config?.height ?: 0,
    )
  }

  /** (stage 3.5) What the picture may take; from then on [QuicEvents.onEncodeAs] says how to encode. Again at any time. */
  fun limitVideo(handle: Long, wish: VideoWish): Boolean = guarded(false) { nativeLimitVideo(handle, wish.maxRes, wish.fps, wish.kbps, wish.adapt) }

  /** As the frame's header says it (the `video` vectors; written by the Rust core). */
  private fun codecNumber(codec: VideoCodec): Int = when (codec) {
    VideoCodec.H264 -> 1
    VideoCodec.HEVC -> 2
  }

  /**
   * Answers an [QuicFileEvents.onFileOffer]. [err] 0 = accept: [fd] is the file to write (detached, it is the core's from this call on: it
   * is closed even when the answer is too late) and [have] the bytes it already holds; otherwise a [QuicFileStream.WireError] number and
   * no file ([fd] -1). False = too late or no such session.
   */
  fun fileDecide(handle: Long, key: Long, have: Long, fd: Int, err: Int): Boolean = guarded(false) { nativeFileDecide(handle, key, have, fd, err) }

  /** Answers an [QuicFileEvents.onFileWritten]: [err] 0 = the file is in its final place (the Mac hears `ok`), else a WireError number. */
  fun fileFinish(handle: Long, key: Long, err: Int): Boolean = guarded(false) { nativeFileFinish(handle, key, err) }

  /**
   * DEBUG AID (stage 2.4): the Mac is sent a file of [size] bytes of the test pattern `(i*31+7)%251` under [id] / [name] over a new bidirectional
   * stream; the verdict arrives as [QuicFileEvents.onTestFileSent]. Only the debug broadcast receiver reaches this (the real sender is stage 2.5).
   * False = no such session or the arguments were unusable.
   */
  fun sendTestFile(handle: Long, size: Long, id: String, name: String): Boolean = guarded(false) { nativeSendTestFile(handle, size, id, name) }

  /**
   * (stage 2.5) Sends the file behind [fd] to the Mac under `id`/`name`/`dir`/`mime`/`size`/`mtime` over a new bidirectional stream. [fd] is a
   * detached descriptor (`ParcelFileDescriptor.detachFd`): from this call on it is the core's, see [SendStart]. Progress and the verdict
   * arrive as [QuicFileEvents.onFileProgress] / [QuicFileEvents.onFileSent] under [key], which the caller keeps unique.
   */
  fun sendFile(handle: Long, key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long, fd: Int): SendStart {
    if (!isAvailable()) return SendStart.NOT_REACHED
    return try {
      if (nativeSendFile(handle, key, id, name, dir, mime, size, mtime, fd)) SendStart.STARTED else SendStart.CLOSED
    } catch (e: UnsatisfiedLinkError) {
      loadFailure = e.javaClass.simpleName
      SendStart.NOT_REACHED
    }
  }

  /** Stops the send under [key]: the stream is reset (the Mac keeps what it has) and the send ends with a `cancelled` verdict. */
  fun cancelFile(handle: Long, key: Long): Boolean = guarded(false) { nativeCancelFile(handle, key) }

  /** (stage 2.9) Stops the file being RECEIVED under [key]: the Mac hears `cancelled`, the partial stays. False = nothing to stop any more. */
  fun cancelReceive(handle: Long, key: Long): Boolean = guarded(false) { nativeCancelReceive(handle, key) }

  /** Closes and forgets [handle]. Waits (a few seconds at most) for the close to leave the socket, so call it off the main thread. */
  fun close(handle: Long, code: Int = 0) {
    guarded(Unit) { nativeClose(handle, code) }
  }

  private fun <T> guarded(fallback: T, block: () -> T): T {
    if (!isAvailable()) return fallback
    return try {
      block()
    } catch (e: UnsatisfiedLinkError) {
      loadFailure = e.javaClass.simpleName
      fallback
    }
  }

  private fun callNative(block: () -> String): String? {
    if (!isAvailable()) return null
    return try {
      block()
    } catch (e: UnsatisfiedLinkError) {
      // Loaded, but the entry point is missing: a stale .so built from older sources.
      loadFailure = e.javaClass.simpleName
      null
    }
  }

  @JvmStatic private external fun nativePing(): String

  @JvmStatic private external fun nativeProbe(): String

  @JvmStatic private external fun nativeConnect(host: String, port: Int, fpHex: String, tokB64: String, events: QuicEvents): Long

  @JvmStatic private external fun nativeSessionWrite(handle: Long, line: String): Boolean

  @JvmStatic private external fun nativeSendDatagram(handle: Long, bytes: ByteArray): Boolean

  @JvmStatic private external fun nativeOpenUni(handle: Long, channel: Int): Long

  @JvmStatic private external fun nativeStreamWrite(handle: Long, id: Long, bytes: ByteArray): Boolean

  @JvmStatic private external fun nativeStreamFinish(handle: Long, id: Long): Boolean

  @JvmStatic private external fun nativeSendFrame(
    handle: Long, channel: Int, data: ByteBuffer, offset: Int, size: Int, ptsUs: Long, codec: Int, width: Int, height: Int,
  ): Boolean

  @JvmStatic private external fun nativeLimitVideo(handle: Long, maxRes: Int, fps: Int, maxKbps: Int, adapt: Boolean): Boolean

  @JvmStatic private external fun nativeFileDecide(handle: Long, key: Long, have: Long, fd: Int, err: Int): Boolean

  @JvmStatic private external fun nativeFileFinish(handle: Long, key: Long, err: Int): Boolean

  @JvmStatic private external fun nativeSendTestFile(handle: Long, size: Long, id: String, name: String): Boolean

  @JvmStatic private external fun nativeSendFile(
    handle: Long, key: Long, id: String, name: String, dir: String?, mime: String, size: Long, mtime: Long, fd: Int,
  ): Boolean

  @JvmStatic private external fun nativeCancelFile(handle: Long, key: Long): Boolean

  @JvmStatic private external fun nativeCancelReceive(handle: Long, key: Long): Boolean

  @JvmStatic private external fun nativeClose(handle: Long, code: Int)
}
