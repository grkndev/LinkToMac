import Foundation

/// When each frame of the phone's screen is shown (QUIC plan, stage 3.6). Pure.
///
/// Frames leave the phone evenly and arrive unevenly: the encoder and the Wi-Fi take a little longer for some. Shown as they arrive, one stays for two
/// refreshes of the Mac's screen and the next is never seen, which looks restless although nothing is missing. So every frame waits until nearly all
/// frames would have been there, and gets a refresh of its own.
struct FramePacer {
    /// The refreshes of the Mac's screen: one of them, and the time between two. Seconds of the host clock.
    struct Grid: Equatable, Sendable {
        var refresh: Double
        var interval: Double
    }

    /// A frame has to be there this long before it is shown, to be decoded and put on the screen. Measured by reading frame numbers off the screen: with
    /// 4 ms five frames a second were not seen, with 8 two and a half, with 12 one.
    static let lead = 0.012
    /// The most a frame waits for slower ones. On a link that pauses, the pause is seen; waiting for the longest would put everything behind all the time.
    static let mostWait = 0.034
    private static let share = 0.95, window = 4.0, enough = 12

    private var delays: [(at: Double, delay: Double)] = []
    private(set) var wait = 0.0
    private var last: (pts: Double, shown: Double)?

    /// The refresh at which a frame is to be seen. `nil`: at once (too little is known yet).
    mutating func refresh(pts: Double, arrived: Double, grid: Grid) -> Double? {
        let delay = arrived - pts
        delays.append((arrived, delay))
        delays.removeAll { $0.at < arrived - Self.window }
        guard delays.count >= Self.enough, grid.interval > 0 else {
            last = nil
            return nil
        }
        let sorted = delays.map(\.delay).sorted(), quickest = sorted[0]
        let wanted = min(sorted[min(sorted.count - 1, Int(Double(sorted.count) * Self.share))] - quickest, Self.mostWait)
        // Longer soon, shorter slowly: a wait that swings would itself be seen.
        wait += wanted > wait ? min(wanted - wait, 0.001) : max(wanted - wait, -0.000_1)

        // In refreshes, counted from `grid.refresh`.
        let due = (pts + quickest + wait + Self.lead - grid.refresh) / grid.interval
        let earliest = ((arrived + Self.lead - grid.refresh) / grid.interval).rounded(.up)
        var turn = due.rounded(.up)
        if let last {
            // The refresh that follows from the frame before, as long as it is about right. The phone and the Mac do not tick alike, and a time that
            // lies near a refresh would fall now on this side of it, now on that.
            let before = ((last.shown - grid.refresh) / grid.interval).rounded()
            let next = before + max(1, ((pts - last.pts) / grid.interval).rounded())
            if next - due > -0.25, next - due < 1.25 { turn = next }
            turn = max(turn, before)
        }
        turn = max(turn, earliest)
        let shown = grid.refresh + turn * grid.interval
        last = (pts, shown)
        return shown
    }
}
