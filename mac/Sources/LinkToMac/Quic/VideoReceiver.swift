import Foundation

/// Puts the frames back in order (QUIC plan, stage 3.4). Every frame has a stream of its own, so a later one can overtake an earlier one, and one
/// the phone left out never comes. Pure: the clock is passed in, and what to do comes back as a list.
///
/// A frame can be shown when the one before it was. Behind a gap the frames wait; if it has not closed after `patienceMs` a key frame is asked for.
/// Whichever comes first wins: the missing frame (and everything goes on in order) or a key frame (and the picture jumps to it).
struct VideoReceiver {
    enum Output: Equatable, Sendable {
        case show(VideoFrame)
        case askForKey
    }

    static let patienceMs: Int64 = 100
    static let askAgainMs: Int64 = 500
    static let maxWaiting = 120
    static let maxWaitingBytes = 16 * 1024 * 1024

    /// The frame that can be shown next. Nil: only a key frame can, nothing was shown yet or too much was missing.
    private var next: UInt32?
    private var waiting: [UInt32: VideoFrame] = [:]
    private var waitingBytes = 0
    /// Since when something is missing, and when it was last asked for.
    private var gapSince: Int64?
    private var askedAt: Int64?

    /// For the measurements. `late`: came after the picture had gone on without them.
    private(set) var arrived = 0, late = 0, asked = 0

    /// When `tick` is due.
    var nextDeadlineMs: Int64? {
        gapSince.map { since in askedAt.map { $0 + Self.askAgainMs } ?? since + Self.patienceMs }
    }

    mutating func arrived(_ frame: VideoFrame, nowMs: Int64) -> [Output] {
        arrived += 1
        if let next, Self.distance(frame.number, next) < 0 {
            late += 1
            return []
        }
        var out: [Output] = []
        if frame.isKey || frame.number == next {
            show(frame, &out)
            for number in waiting.keys where Self.distance(number, frame.number) < 0 { forget(number) }
            while let number = next, let following = waiting[number] {
                forget(number)
                show(following, &out)
            }
            gapSince = waiting.isEmpty ? nil : nowMs
            askedAt = nil
            return out
        }
        waiting[frame.number] = frame
        waitingBytes += frame.data.count
        if gapSince == nil { gapSince = nowMs }
        if waiting.count > Self.maxWaiting || waitingBytes > Self.maxWaitingBytes {
            // So much is not coming back in order: begin anew with a key frame.
            waiting.removeAll()
            waitingBytes = 0
            next = nil
            if askedAt == nil { ask(nowMs, &out) }
        }
        return out
    }

    /// At `nextDeadlineMs`.
    mutating func tick(nowMs: Int64) -> [Output] {
        guard let due = nextDeadlineMs, nowMs >= due else { return [] }
        var out: [Output] = []
        ask(nowMs, &out)
        return out
    }

    private mutating func ask(_ nowMs: Int64, _ out: inout [Output]) {
        askedAt = nowMs
        asked += 1
        out.append(.askForKey)
    }

    private mutating func show(_ frame: VideoFrame, _ out: inout [Output]) {
        out.append(.show(frame))
        next = frame.number &+ 1
    }

    private mutating func forget(_ number: UInt32) {
        waitingBytes -= waiting.removeValue(forKey: number)?.data.count ?? 0
    }

    /// How far `a` is ahead of `b`; the numbers wrap around.
    private static func distance(_ a: UInt32, _ b: UInt32) -> Int32 { Int32(bitPattern: a &- b) }
}
