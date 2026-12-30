package expo.modules.selfadb.quic

import java.io.File

/**
 * What the WebSocket inbox ([expo.modules.selfadb.FileInbox]) and the QUIC receiver ([QuicFileReceiver]) ask of each other so ONE file can
 * continue on the other path (plan stage 2.7, Faz 2). Plain Kotlin: the real implementations are those two classes, the tests use both.
 */
interface WsBridge {
  /**
   * An idle QUIC partial of [id] (its register entry is valid, its row still exists, is pending and ours, nobody is writing it, it has not been
   * quiet for more than six hours) that the WebSocket path may continue in, opened for writing; null otherwise. [count] is the number of
   * chunks of the WebSocket transfer. The leading chunks it already covers ([CrossResume.chunks], never the last one) are in
   * [WsContinuation.coveredChunks]. While the continuation lives the QUIC side refuses the id (`busy`).
   */
  fun claimForWs(id: String, count: Int): WsContinuation?

  /** Every chunk of the continuation is in: `IS_PENDING=0`, the register entry is forgotten. The file's URI, or null when it did not work. */
  fun publishFromWs(id: String): String?

  /** The continuation ended without publishing (dropped, taken over by QUIC): the row and the register entry stay for a later resume. */
  fun wsDone(id: String)
}

/** A QUIC partial opened for the WebSocket path to write chunks into at `seq × 640 KiB`. The caller closes [writer]. */
class WsContinuation(val coveredChunks: Int, val writer: PendingWriter)

/** What the QUIC receiver asks the WebSocket inbox when an offer arrives. */
interface WsPartialSource {
  /** Lets go of the half-received WebSocket transfer of [id] so QUIC can take it over; see [WsRelease]. */
  fun release(id: String, quietForMs: Long = 3_000L): WsRelease
}

sealed class WsRelease {
  /** Nothing to take over. */
  object None : WsRelease()

  /** The transfer is being written right now (a chunk arrived less than `quietForMs` ago): not ours to take. */
  object Busy : WsRelease()

  /** A quiet partial: [file] holds [chunks] leading chunks in a row. The caller owns the file from now on. */
  class Released(val file: File, val chunks: Int) : WsRelease()
}
