import Foundation

/// How a half-received file carries over from one path to the other (plan stage 2.7, Faz 2). The WebSocket path counts **chunks** of
/// 640 KiB; the QUIC path counts **bytes** and rounds a partial's length DOWN to a whole MiB, because the last block of an interrupted
/// write may be torn. These four numbers are the whole rule, in one place; the Kotlin twin is `quic/CrossResume.kt` and both run the
/// `cross_resume` section of `protocol-vectors/quic-control.json`. Foundation only (compiled into `LinkToMacTests`).
enum CrossResume {
    /// The WebSocket path's chunk size (`FileFrame.chunkRawBytes`, pinned by a test).
    static let chunkBytes: Int64 = 640 * 1024
    /// The QUIC receiver's resume granularity (`QuicFileReceiverRules.block`, pinned by a test).
    static let quicBlock: Int64 = 1_048_576

    /// WS → QUIC: the bytes a WebSocket partial with `chunks` leading chunks covers.
    static func bytes(fromChunks chunks: Int) -> Int64 { Int64(max(0, chunks)) * chunkBytes }

    /// What the QUIC receiver answers for a partial of `length` bytes: rounded DOWN to a whole MiB.
    static func quicHave(length: Int64) -> Int64 { max(0, length) / quicBlock * quicBlock }

    /// QUIC → WS: how many leading chunks a WebSocket transfer may count as already stored for a QUIC partial of `length` bytes (the QUIC
    /// rounding first, then whole chunks; a half chunk is sent again).
    static func chunks(fromQuicLength length: Int64) -> Int { Int(quicHave(length: length) / chunkBytes) }

    /// WS → QUIC, both steps: what the QUIC receiver answers for a WebSocket partial with `chunks` leading chunks.
    static func quicHave(fromChunks chunks: Int) -> Int64 { quicHave(length: bytes(fromChunks: chunks)) }
}
