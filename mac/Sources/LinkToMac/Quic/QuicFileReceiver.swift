import Foundation

/// The Mac's rules for ONE incoming QUIC file (stage 2.4 of `docs/plans/2026-11-14-quic-data-plane.md`): may this header be accepted, and
/// from which byte does the sender resume? Pure and Foundation only (compiled into `LinkToMacTests`): every fact about the disk comes in
/// as a plain value, so each branch is pinned by a test without touching a disk. The Kotlin twin is `QuicFileReceiver.offer` (stage 2.3);
/// the order of the checks is the same on purpose, so a phone and a Mac refuse the same offer with the same code.
///
/// Why a free-space margin: macOS and APFS need room for themselves, and a download that fills the volume to the last byte leaves the
/// system unable to write its own files. 64 MiB is the figure the phone uses (measured there in stage 0.10).
enum QuicFileReceiverRules {
    /// A resume point is always a multiple of this: a torn last block is written again (the phone does the same).
    static let block: Int64 = 1_048_576
    static let spaceMargin: Int64 = 64 * 1_048_576
    static let maxActive = 2
    /// An unfinished `.qpart` older than this is deleted at launch (stage 2.6 decides the rest of the retention rules).
    static let staleAge: TimeInterval = 6 * 3600

    /// One volume as the rules see it: an identifier (two files on the same volume can be renamed into place, on different volumes a
    /// rename becomes a copy) and the bytes a download may still use.
    struct Volume: Equatable, Sendable {
        var id: String
        var free: Int64
    }

    enum Decision: Equatable, Sendable {
        /// Take it. `reuseExisting`: keep the `.qpart` on disk and cut it to `have`; otherwise start a new file.
        case accept(have: Int64, reuseExisting: Bool)
        case refuse(QuicFileStream.WireError)
    }

    /// - Parameters:
    ///   - activeIds: transfers being received right now.
    ///   - existingLength: length of `<id>.qpart` on disk, nil when there is none.
    ///   - partial: the volume the `.qpart` lives on.
    ///   - destination: the volume of the save folder.
    static func decide(header: QuicFileStream.Header, activeIds: Set<String>, existingLength: Int64?,
                       partial: Volume, destination: Volume) -> Decision {
        // The id becomes a file name, so this is a security check, not a format check.
        guard QuicFileStream.isId(header.id) else { return .refuse(.badId) }
        if activeIds.count >= maxActive { return .refuse(.tooMany) }
        if activeIds.contains(header.id) { return .refuse(.busy) }

        var have: Int64 = 0
        var reuse = false
        if let length = existingLength, length <= header.size {
            have = length / block * block
            reuse = true
        }
        // A `.qpart` longer than the file cannot belong to it: it is thrown away and the file starts over.

        if partial.free < header.size - have + spaceMargin { return .refuse(.space) }
        // A save folder on another volume turns the final rename into a copy: the whole file is needed there as well, and it is needed
        // at the same time as the `.qpart`, which is only deleted after the copy.
        if destination.id != partial.id, destination.free < header.size + spaceMargin { return .refuse(.space) }
        return .accept(have: have, reuseExisting: reuse)
    }
}
