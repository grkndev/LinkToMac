package expo.modules.selfadb.quic

/**
 * How a half-received file carries over from one path to the other (plan stage 2.7, Faz 2). The WebSocket path counts **chunks** of
 * 640 KiB; the QUIC path counts **bytes** and rounds a partial's length DOWN to a whole MiB, because the last block of an interrupted write
 * may be torn. These four numbers are the whole rule, in one place; the Mac's twin is `CrossResume.swift` and both run the `cross_resume`
 * section of `protocol-vectors/quic-control.json`. Plain Kotlin.
 */
object CrossResume {
  /** The WebSocket path's chunk size (`FileFrame.CHUNK_RAW_BYTES`, pinned by a test). */
  const val CHUNK_BYTES = 640L * 1024

  /** The QUIC receiver's resume granularity (`QuicFileReceiver.BLOCK`, pinned by a test). */
  const val QUIC_BLOCK = 1024L * 1024

  /** WS → QUIC: the bytes a WebSocket partial with [chunks] leading chunks covers. */
  fun bytes(chunks: Int): Long = maxOf(0, chunks).toLong() * CHUNK_BYTES

  /** What the QUIC receiver answers for a partial of [length] bytes: rounded DOWN to a whole MiB. */
  fun quicHave(length: Long): Long = maxOf(0L, length) / QUIC_BLOCK * QUIC_BLOCK

  /** QUIC → WS: how many leading chunks a WebSocket transfer may count as already stored for a QUIC partial of [length] bytes. */
  fun chunks(quicLength: Long): Int = (quicHave(quicLength) / CHUNK_BYTES).toInt()

  /** WS → QUIC, both steps: what the QUIC receiver answers for a WebSocket partial with [chunks] leading chunks. */
  fun quicHaveFromChunks(chunks: Int): Long = quicHave(bytes(chunks))
}
