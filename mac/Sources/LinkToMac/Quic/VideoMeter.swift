#if DEBUG
import Foundation

/// Debug builds: what arrives of the phone's screen, in numbers, until stage 3.6 shows it. `quic-device-test.sh castvideo` reads the lines.
/// It can also keep a few seconds of the picture as a file that a player opens; that is for the test pattern and never happens by itself.
final class VideoMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let log: @Sendable (String) -> Void
    private let nowNs: @Sendable () -> UInt64

    private var firstNumber: UInt32?
    private var lastNumber: UInt32 = 0
    private var shown = 0, keys = 0, bytes = 0
    /// The longest time the picture stood still (ms). Only means something while the phone's screen moves.
    private var longestStop = 0.0
    private var startedNs: UInt64 = 0, lastShownNs: UInt64 = 0
    /// Arrival minus the phone's stamp (ms), and its index of the ten-second window it came in: the two clocks have nothing in common, so only
    /// what is above the smallest difference of a window means anything.
    private var delays: [(window: Int, ms: Double)] = []
    private var picture: VideoFrame.Picture?
    private var keyAskedNs: UInt64?

    private var record: (until: UInt64, url: URL, data: Data, frames: Int)?
    private var recordWish: (seconds: Double, url: URL)?

    init(nowNs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }, log: @escaping @Sendable (String) -> Void) {
        self.nowNs = nowNs
        self.log = log
    }

    func shown(_ frame: VideoFrame) {
        lock.withLock {
            let now = nowNs()
            if let fresh = frame.picture {
                keys += 1
                if let asked = keyAskedNs { log("KEY after \((now - asked) / 1_000_000) ms") }
                keyAskedNs = nil
                if fresh != picture {
                    let gap = lastShownNs == 0 ? 0 : (now - lastShownNs) / 1_000_000
                    log("VIDEO now \(fresh.codec.rawValue) \(fresh.width)x\(fresh.height), \(gap) ms after the last frame")
                    picture = fresh
                }
            }
            if firstNumber == nil { (firstNumber, startedNs) = (frame.number, now) } else { longestStop = max(longestStop, (Double(now) - Double(lastShownNs)) / 1e6) }
            lastNumber = frame.number
            lastShownNs = now
            shown += 1
            bytes += frame.data.count
            delays.append((Int((now - startedNs) / 10_000_000_000), Double(now) / 1e6 - Double(frame.ptsUs) / 1e3))
            keep(frame, now)
        }
    }

    /// From here on.
    func restart() {
        lock.withLock {
            firstNumber = nil
            (shown, keys, bytes, longestStop) = (0, 0, 0, 0)
            delays.removeAll()
        }
    }

    func keyAsked() { lock.withLock { keyAskedNs = nowNs() } }

    func report(late: Int, asked: Int) {
        lock.withLock {
            let expected = firstNumber.map { Int(lastNumber &- $0) + 1 } ?? 0
            let floor = Dictionary(grouping: delays, by: \.window).mapValues { $0.map(\.ms).min() ?? 0 }
            let above = delays.map { $0.ms - (floor[$0.window] ?? 0) }.sorted()
            func part(_ p: Double) -> Double { above.isEmpty ? 0 : above[min(above.count - 1, Int(Double(above.count) * p))] }
            let seconds = Double(lastShownNs &- startedNs) / 1e9
            log(String(format: "VIDEO STATS shown=%d missing=%d late=%d asked=%d keys=%d fps=%.1f kbps=%.0f median=%.1f p95=%.1f p99=%.1f max=%.1f stop=%.0f",
                       shown, expected - shown, late, asked, keys, seconds > 0 ? Double(shown - 1) / seconds : 0,
                       seconds > 0 ? Double(bytes) * 8 / seconds / 1000 : 0, part(0.5), part(0.95), part(0.99), above.last ?? 0, longestStop))
        }
    }

    /// Keeps the next `seconds`, from a key frame on, as a raw stream at `url`.
    func record(seconds: Double, to url: URL) { lock.withLock { recordWish = (seconds, url) } }

    private func keep(_ frame: VideoFrame, _ now: UInt64) {
        if let wish = recordWish, frame.isKey {
            record = (now + UInt64(wish.seconds * 1e9), wish.url, Data(), 0)
            recordWish = nil
        }
        guard var running = record else { return }
        if now > running.until {
            record = nil
            let written = (try? running.data.write(to: running.url)) != nil
            log("RECORDED \(running.frames) frames, \(written ? "written" : "NOT written")")
            return
        }
        running.data.append(frame.data)
        running.frames += 1
        record = running
    }
}
#endif
