#if DEBUG
import CoreMedia
import Foundation
import VideoToolbox

/// Debug builds: how long this Mac needs to decode a frame of the phone's screen (QUIC plan, stage 3.6). The layer that shows the picture does not say, so
/// the same samples go through a decoder of our own beside it. Only measures while it is switched on.
final class VideoDecodeMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let log: @Sendable (String) -> Void
    private var on = false
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var codec = VideoCodec.h264
    private var times: [Double] = []
    private var errors = 0

    init(log: @escaping @Sendable (String) -> Void) { self.log = log }

    func measure(_ wanted: Bool) {
        lock.withLock {
            on = wanted
            (times, errors) = ([], 0)
            stop()
        }
    }

    func take(_ sample: CMSampleBuffer, _ codec: VideoCodec, isKey: Bool) {
        lock.withLock {
            guard on, let fresh = CMSampleBufferGetFormatDescription(sample) else { return }
            if session == nil, !isKey { return }   // from the middle of a stream nothing can be decoded, which says nothing about the decoder
            if session == nil || format.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: fresh) }) ?? true {
                stop()
                (format, self.codec, times, errors) = (fresh, codec, [], 0)
                VTDecompressionSessionCreate(allocator: nil, formatDescription: fresh, decoderSpecification: nil, imageBufferAttributes: nil,
                                             outputCallback: nil, decompressionSessionOut: &session)
            }
            guard let session else { errors += 1; return }
            let begun = DispatchTime.now().uptimeNanoseconds
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, _, _, _ in
                let took = Double(DispatchTime.now().uptimeNanoseconds - begun) / 1e6
                // Not on this thread: a decoder that answers at once would wait for the lock that is held here.
                DispatchQueue.global(qos: .utility).async { self?.note(status == noErr ? took : nil) }
            }
        }
    }

    private func note(_ took: Double?) { lock.withLock { if let took { times.append(took) } else { errors += 1 } } }

    func report() {
        lock.withLock {
            let sorted = times.sorted()
            func part(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
            log(String(format: "DECODE %@ frames=%d errors=%d median=%.1f p95=%.1f p99=%.1f max=%.1f", codec.rawValue, sorted.count, errors,
                       part(0.5), part(0.95), part(0.99), sorted.last ?? 0))
        }
    }

    private func stop() {
        if let session { VTDecompressionSessionInvalidate(session) }
        (session, format) = (nil, nil)
    }
}

/// Debug builds: how evenly the frames of the last twenty seconds were shown, and how they would have been if each had been shown as it came. Counted from
/// the times, not seen on the screen.
struct PaceMeter {
    private var items: [(arrived: Double, refresh: Double, interval: Double, drawn: Double)] = []

    /// `drawn`: when the phone drew the frame, on the phone's own clock.
    mutating func note(arrived: Double, refresh: Double, drawn: Double, _ grid: FramePacer.Grid) {
        items.append((arrived, refresh, grid.interval, drawn))
        // The refresh it would have had without waiting, on the same grid.
        direct.append(refresh - ((refresh - arrived - FramePacer.lead) / grid.interval).rounded(.down) * grid.interval)
        if items.count > 1200 { items.removeFirst(); direct.removeFirst() }
    }

    private var direct: [Double] = []

    /// From the moment the phone drew a frame to the refresh that shows it here (stage 3.10). `ahead`: what has to be added to the phone's clock to get this
    /// Mac's; the script works it out over the cable. The time a panel needs to light up is in neither end.
    func latency(ahead: Double) -> String {
        let all = items.map { ($0.refresh - $0.drawn - ahead) * 1000 }.sorted(), arrived = items.map { ($0.arrived - $0.drawn - ahead) * 1000 }.sorted()
        guard let least = all.first, let most = all.last else { return "LATENCY nothing" }
        func part(_ of: [Double], _ p: Double) -> Double { of[min(of.count - 1, Int(Double(of.count) * p))] }
        return String(format: "LATENCY frames=%d median=%.0f p95=%.0f min=%.0f max=%.0f arrived=%.0f", all.count, part(all, 0.5), part(all, 0.95), least, most, part(arrived, 0.5))
    }

    func line(paced: Bool, wait: Double) -> String {
        guard let first = items.first, let last = items.last, last.arrived > first.arrived else { return "PACE nothing" }
        let seconds = last.arrived - first.arrived
        func unseen(_ times: [Double]) -> Double { Double(zip(times, times.dropFirst()).filter { $1 - $0 < first.interval / 2 }.count) / seconds }
        let waits = zip(items, direct).map { ($0.refresh - $1) * 1000 }.sorted()
        return String(format: "PACE on=%d frames=%d fps=%.1f unseen=%.1f unseen_direct=%.1f added=%.0f wait=%.0f", paced ? 1 : 0, items.count, Double(items.count) / seconds,
                      unseen(paced ? items.map(\.refresh) : direct), unseen(direct), waits[waits.count / 2], wait * 1000)
    }
}
#endif
