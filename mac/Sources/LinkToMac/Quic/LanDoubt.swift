import Foundation

/// A phone that vanishes says no goodbye (plan stage 2.11): the QUIC stream breaks after 30 s, but the LAN socket's record of it stays (the Mac
/// never pings), so the transport rule still says "LAN" while nobody is there. A file only QUIC can carry must not fail in that window. So after
/// two failed attempts the sender doubts the link: the phone's LAN socket is dropped, a phone that is there authenticates again within a second or
/// two, and this rule decides.
///
/// - No answer: the phone is away. The file waits for the LAN, however often that happens.
/// - An answer: the phone is there and QUIC itself is the problem. The file waits too, which means it is tried again at once, but only until it
///   has come back here `maxStrikes` times in a row without `minProgress` new bytes; then it fails, or it would go round for ever.
///
/// Pure; the caller guards it. The phone's twin is `quic/LanDoubt.kt`; change both together.
struct LanDoubt {
    static let maxStrikes = 3
    static let minProgress: Int64 = 1 << 20
    static let answerTimeout: TimeInterval = 10
    static let answerInterval: TimeInterval = 0.2

    private var seen: [String: (best: Int64, strikes: Int)] = [:]

    /// `reached`: how far into the file the last attempts got. False = give up on it.
    mutating func mayWait(id: String, reached: Int64, answered: Bool) -> Bool {
        guard answered else {
            seen[id] = nil
            return true
        }
        guard let before = seen[id], reached < before.best + Self.minProgress else {
            seen[id] = (reached, 1)
            return true
        }
        guard before.strikes + 1 < Self.maxStrikes else {
            seen[id] = nil
            return false
        }
        seen[id] = (before.best, before.strikes + 1)
        return true
    }
}
