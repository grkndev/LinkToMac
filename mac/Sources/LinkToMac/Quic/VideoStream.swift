import Foundation

/// One encoded frame of the phone's screen, as it came off its stream (QUIC plan, stage 3.4).
struct VideoFrame: Equatable, Sendable {
    /// What a key frame says about the picture that begins with it.
    struct Picture: Equatable, Sendable {
        var codec: VideoCodec
        var width: Int
        var height: Int
    }

    var number: UInt32
    /// The phone's monotonic clock: good for distances between frames, not for the time of day.
    var ptsUs: UInt64
    /// There for a key frame and only then.
    var picture: Picture?
    /// Annex-B. A key frame brings its parameter sets along.
    var data: Data

    var isKey: Bool { picture != nil }
}

/// The bytes in front of a frame: one unidirectional stream per frame. Written by the phone's Rust core (`quic-core/src/video.rs`) and pinned by
/// the `video` section of `protocol-vectors/quic-control.json`.
enum VideoStream {
    static let maxFrameBytes = 8 * 1024 * 1024
    /// The line on the session stream that asks the phone for a key frame.
    static let keyRequest = "KEY"

    struct Header: Equatable, Sendable {
        var channel: QuicChannel
        var number: UInt32
        var ptsUs: UInt64
        /// How many bytes of picture data follow. A stream that was taken back ends before that.
        var length: Int
        var picture: VideoFrame.Picture?
    }

    enum Decoded: Equatable, Sendable {
        case needMore
        case header(Header, consumed: Int)
        case invalid
    }

    static func decode(_ bytes: [UInt8]) -> Decoded {
        let channel: QuicChannel, start: Int
        switch QuicChannel.parse(bytes) {
        case .needMoreBytes: return .needMore
        case .unknown: return .invalid
        case let .channel(known, consumed):
            guard !known.isBidirectional else { return .invalid }
            (channel, start) = (known, consumed)
        }
        func number(_ offset: Int, _ count: Int) -> UInt64 {
            bytes[(start + offset) ..< (start + offset + count)].reduce(0) { $0 << 8 | UInt64($1) }
        }
        guard bytes.count >= start + 17 else { return .needMore }
        let length = number(13, 4)
        guard (1 ... UInt64(maxFrameBytes)).contains(length) else { return .invalid }
        var header = Header(channel: channel, number: UInt32(number(1, 4)), ptsUs: number(5, 8), length: Int(length))
        guard bytes[start] & 1 == 1 else { return .header(header, consumed: start + 17) }
        guard bytes.count >= start + 22 else { return .needMore }
        let codecs: [UInt64: VideoCodec] = [1: .h264, 2: .hevc]
        let width = Int(number(18, 2)), height = Int(number(20, 2))
        guard let codec = codecs[number(17, 1)], width > 0, height > 0 else { return .invalid }
        header.picture = .init(codec: codec, width: width, height: height)
        return .header(header, consumed: start + 22)
    }
}
