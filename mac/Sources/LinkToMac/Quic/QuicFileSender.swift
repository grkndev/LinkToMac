import Foundation

/// A bidirectional stream toward the phone, as the file sender sees it (stage 2.5). A protocol so the whole sending rule set can be tried
/// without a network: the real one wraps an `NWConnection` (`QuicListener.openFileStream`), the tests use a scripted fake.
/// Completions may arrive on any thread; the sender hops to its own queue.
protocol QuicFileStreamIO: AnyObject, Sendable {
    /// Queues `data` (nil = nothing) on the stream; `final` ends the Mac's side (FIN). `completion(true)` = the stack took it (not "delivered").
    func send(_ data: Data?, final: Bool, completion: @escaping @Sendable (Bool) -> Void)
    /// One complete `u16 BE length ‖ JSON` message from the phone, or nil when the stream ended or failed first.
    func receiveMessage(_ done: @escaping @Sendable ([UInt8]?) -> Void)
    /// Drops the stream: the phone sees a broken transfer (and keeps what it has), not a finished one.
    func cancel()
}

/// Where a sent file's bytes come from.
protocol QuicFileSource: AnyObject, Sendable {
    /// Up to `count` bytes at `offset`; fewer only at the end of the file; nil = unreadable.
    func read(offset: Int64, count: Int, done: @escaping @Sendable (Data?) -> Void)
}

/// Sends ONE file over a QUIC stream (stage 2.5): header, the phone's `have`, the rest of the bytes with flow control, the FIN as its own
/// empty final message, then the phone's receipt. `delivered` means the phone said the file is in its final place; nothing earlier is a
/// delivery.
///
/// **The rules this holds (and `QuicFileSenderTests` pins):**
///  - at most 4 blocks of 1 MiB are queued at once; with a rate limit set, blocks are 64 KiB, at most 1 MiB is queued, and every block waits
///    for its tokens (`TokenBucket`; the rate can change while it runs);
///  - the FIN goes out right after the last data is queued, as a separate empty `.finalMessage` (stage 0.6: a final message that carries
///    data left the tail undelivered when other sends were in flight);
///  - a `have` from the phone skips those bytes (the source is read from there); `have == size` sends nothing but the FIN;
///  - exactly one outcome, whatever races: a cancel, a failed send and the receipt can all arrive in any order;
///  - the phone's answer is listened for WHILE the body flows (stage 2.9): a refusal in the middle (no space left, a write error, the person
///    pressed Cancel) ends the transfer as `refused`. A failed send alone does not say why, so the sender stops and waits `answerGrace` for
///    that answer before it says `broke` (which would make the app send the file again by itself). An `ok` before the body ended is nonsense;
///  - a source that gives fewer bytes than the header promised ends the transfer as `sourceChanged` and the stream is dropped, so the phone
///    keeps its partial file rather than taking a short one for a whole one.
///
/// Everything runs on `queue` (the listener's queue in the app); `start`, `cancel` and `setRate` may be called from anywhere.
final class QuicFileSender: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case delivered(have: Int64)
        /// The phone said no; nil is a code this version does not know.
        case refused(QuicFileStream.WireError?)
        case cancelled
        /// The stream or the connection broke, or the phone's answer made no sense. Sending again resumes.
        case broke
        /// The file could not be read, or ended before its size (it changed while sending).
        case sourceChanged
    }

    struct Config: Sendable {
        var block = 1_048_576
        var maxInFlightBlocks = 4
        var limitedBlock = 65_536
        var limitedInFlightBytes = 1_048_576
        var burst = 65_536
        /// How long the phone's answer may still take after a send failed (the refusal and the stopped stream travel separately).
        var answerGrace: DispatchTimeInterval = .seconds(2)
    }

    private let io: QuicFileStreamIO
    private let source: QuicFileSource
    private let header: QuicFileStream.Header
    private let queue: DispatchQueue
    private let config: Config
    private let now: @Sendable () -> UInt64
    private let progress: @Sendable (Int64) -> Void
    private let completion: @Sendable (Outcome) -> Void

    private enum Phase { case idle, header, body, result, done }
    private var phase = Phase.idle
    private var have: Int64 = 0
    private var offset: Int64 = 0
    private var processed: Int64 = 0
    private var inFlightBlocks = 0
    private var inFlightBytes = 0
    private var reading = false
    private var finalQueued = false
    /// A send failed: nothing more is sent, only the phone's answer is still awaited (for `answerGrace`).
    private var sendFailed = false
    private var bucket: TokenBucket?
    private var rate: Double = 0

    /// `progress` gets the bytes the stack has taken so far (a resumed transfer starts at `have`); it is NOT delivery. `completion` runs once.
    init(io: QuicFileStreamIO, source: QuicFileSource, header: QuicFileStream.Header, queue: DispatchQueue, config: Config = Config(),
         now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         progress: @escaping @Sendable (Int64) -> Void, completion: @escaping @Sendable (Outcome) -> Void) {
        self.io = io
        self.source = source
        self.header = header
        self.queue = queue
        self.config = config
        self.now = now
        self.progress = progress
        self.completion = completion
    }

    func start() {
        queue.async { [self] in
            guard phase == .idle else { return }
            phase = .header
            io.send(Data(QuicFileStream.encodeHeader(header)), final: false) { [self] ok in
                queue.async { [self] in if !ok { sendBroke() } }
            }
            io.receiveMessage { [self] bytes in queue.async { [self] in gotHave(bytes) } }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard phase != .done else { return }
            fail(.cancelled)
        }
    }

    /// Bytes per second; 0 = unlimited. May change at any time (the delay controller calls it every 100 ms while a video stream is live).
    func setRate(_ bytesPerSecond: Double) {
        queue.async { [self] in
            rate = max(0, bytesPerSecond)
            if rate > 0 {
                if bucket == nil { bucket = TokenBucket(rate: rate, burst: config.burst, nowNs: now()) } else { bucket?.setRate(rate, nowNs: now()) }
            } else {
                bucket?.setRate(0, nowNs: now())
            }
            if phase == .body { pump() }
        }
    }

    // MARK: steps (all on `queue`)

    private func gotHave(_ bytes: [UInt8]?) {
        guard phase == .header else { return }
        guard let bytes else { return fail(.broke) }
        switch QuicFileStream.parseHave(bytes, size: header.size) {
        case let .have(held):
            have = held
            offset = held
            processed = held
            phase = .body
            io.receiveMessage { [self] bytes in queue.async { [self] in gotResult(bytes) } }
            progress(held)
            pump()
        case let .refused(.known(code)): fail(.refused(code))
        case .refused(.unknown): fail(.refused(nil))
        case .invalid: fail(.broke)
        }
    }

    private func pump() {
        guard phase == .body, !reading, !sendFailed else { return }
        guard offset < header.size else { return queueFinal() }
        let limited = rate > 0
        let n = Int(min(Int64(limited ? config.limitedBlock : config.block), header.size - offset))
        if limited {
            if inFlightBytes > 0, inFlightBytes + n > config.limitedInFlightBytes { return }   // resumes when a send completes
            let wait = bucket?.take(n, nowNs: now()) ?? 0
            if wait > 0 {
                reading = true   // hold the slot while waiting for tokens
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(min(wait, UInt64(Int.max))))) { [self] in
                    reading = false
                    pump()
                }
                return
            }
        } else if inFlightBlocks >= config.maxInFlightBlocks {
            return
        }
        reading = true
        let at = offset
        source.read(offset: at, count: n) { [self] data in
            queue.async { [self] in
                reading = false
                guard phase == .body, !sendFailed else { return }
                guard let data, data.count == n else { return fail(.sourceChanged) }
                offset += Int64(n)
                inFlightBlocks += 1
                inFlightBytes += n
                io.send(data, final: false) { [self] ok in
                    queue.async { [self] in
                        inFlightBlocks -= 1
                        inFlightBytes -= n
                        guard phase == .body || phase == .result else { return }
                        guard ok else { return sendBroke() }
                        processed += Int64(n)
                        progress(processed)
                        if phase == .body { pump() }
                    }
                }
                pump()
            }
        }
    }

    /// Right after the last data was queued: the FIN as its own empty final message, then only the phone's receipt is missing.
    private func queueFinal() {
        guard !finalQueued else { return }
        finalQueued = true
        phase = .result
        io.send(nil, final: true) { [self] ok in
            queue.async { [self] in if !ok { sendBroke() } }
        }
    }

    /// The stream takes no more bytes: the phone stopped it (its answer says why and may still be on its way) or it is gone.
    private func sendBroke() {
        guard phase != .done, !sendFailed else { return }
        sendFailed = true
        queue.asyncAfter(deadline: .now() + config.answerGrace) { [self] in fail(.broke) }   // does nothing when the answer came first
    }

    private func gotResult(_ bytes: [UInt8]?) {
        guard phase == .body || phase == .result else { return }
        guard let bytes else { return fail(.broke) }
        switch QuicFileStream.parseResult(bytes) {
        case .ok where phase == .body: fail(.broke)   // the phone cannot have a file that is still being sent
        case .ok: finish(.delivered(have: have))
        case let .refused(.known(code)): fail(.refused(code))
        case .refused(.unknown): fail(.refused(nil))
        case .invalid: fail(.broke)
        }
    }

    /// Ends the transfer with `outcome` and drops the stream (a delivered file's stream is over anyway).
    private func finish(_ outcome: Outcome) {
        guard phase != .done else { return }
        phase = .done
        io.cancel()
        completion(outcome)
    }

    private func fail(_ outcome: Outcome) { finish(outcome) }
}

/// A file on disk as a [QuicFileSource]: reads happen on their own serial queue, so a slow disk never stalls the listener's queue.
final class FileHandleSource: QuicFileSource, @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "dev.grkn.LinkToMac.quic.filesource")

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.handle = handle
    }

    func read(offset: Int64, count: Int, done: @escaping @Sendable (Data?) -> Void) {
        queue.async { [handle] in
            do {
                try handle.seek(toOffset: UInt64(offset))
                done(try handle.read(upToCount: count) ?? Data())
            } catch {
                done(nil)
            }
        }
    }

    func close() { queue.async { [handle] in try? handle.close() } }
}
