import CryptoKit
import Foundation
import UniformTypeIdentifiers

// Foundation only on purpose: the sender, the planner and the progress model are pure logic, so
// the unit-test target compiles them without dragging AppKit or a running app along.

/// One transfer in flight, for the progress UI. Deliberately unit-agnostic: the receiver counts
/// chunks (it doesn't know the size up front), and the ratio is all the UI needs.
struct TransferProgress: Equatable {
    let name: String
    var done: Int
    var total: Int
    /// The receiving side may stop it: only a file that arrives over QUIC and still has bytes to come (stage 2.9).
    var cancellable = false

    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    var percent: Int { Int((fraction * 100).rounded()) }
}

/// Progress of a whole outgoing batch (one or many files), shown as a single bar.
///
/// The bar is the **batch's** byte progress so it only ever moves forward, while the label names
/// the file in flight with that file's own percentage: `rapor.pdf (50%)`.
struct BatchProgress: Equatable {
    var currentName: String
    var currentDone: Int
    var currentTotal: Int
    /// 1-based position of the file in flight.
    var index: Int
    var count: Int
    var doneBytes: Int
    var totalBytes: Int
    /// Files of this batch that paused until the phone is back on the LAN (stage 2.8).
    var waiting = 0

    /// "1 waiting for Wi-Fi", or nil when nothing waits.
    var waitingLabel: String? { waiting > 0 ? "\(waiting) waiting for Wi-Fi" : nil }

    var currentFraction: Double { currentTotal > 0 ? min(1, Double(currentDone) / Double(currentTotal)) : 0 }
    var currentPercent: Int { Int((currentFraction * 100).rounded()) }
    var overallFraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
    var label: String { "\(currentName) (\(currentPercent)%)" }

    /// The name before anything has been sent, so the zone has something to show immediately.
    static func starting(name: String, count: Int = 1) -> BatchProgress {
        BatchProgress(currentName: name, currentDone: 0, currentTotal: 0, index: 1, count: count,
                      doneBytes: 0, totalBytes: 0)
    }
}

/// What the menu-bar icon shows while files move: one ring for everything in flight, nil when nothing is.
/// Whole percents, so the icon is redrawn when the eye could see a difference and not on every progress report.
struct TransferRing: Equatable {
    enum Direction: Equatable { case sending, receiving, both }
    let direction: Direction
    let percent: Int

    init?(outgoing: BatchProgress?, incoming: TransferProgress?) {
        let fraction: Double
        switch (outgoing, incoming) {
        case (nil, nil): return nil
        case (let out?, nil): (direction, fraction) = (.sending, out.overallFraction)
        case (nil, let file?): (direction, fraction) = (.receiving, file.fraction)
        // Both ways at once: the average, so neither direction hides the other.
        case (let out?, let file?): (direction, fraction) = (.both, (out.overallFraction + file.fraction) / 2)
        }
        percent = Int((fraction * 100).rounded())
    }

    /// For VoiceOver and the tooltip.
    var label: String {
        switch direction {
        case .sending: return "Sending files, \(percent)%"
        case .receiving: return "Receiving a file, \(percent)%"
        case .both: return "Sending and receiving files, \(percent)%"
        }
    }
}

/// Counts files that arrive in one burst, so a multi-file send raises one updating banner instead
/// of one per file. A gap longer than `gap` ends the burst and the next file starts a new count.
struct BurstCounter {
    let gap: TimeInterval
    private var count = 0
    private var last = Date.distantPast

    init(gap: TimeInterval = 30) { self.gap = gap }

    /// Record one arrival at `now`; returns its position in the current burst (1 for the first).
    mutating func note(at now: Date = Date()) -> Int {
        if now.timeIntervalSince(last) > gap { count = 0 }
        last = now
        count += 1
        return count
    }
}

/// A file queued for the phone. `dir` is the folder it sits in relative to the dropped root
/// (`Photos/2024`), nil for a file dropped on its own.
struct OutgoingItem: Equatable, Sendable {
    let url: URL
    let name: String
    let dir: String?
    let size: Int
    /// Modification time (seconds). Part of the transfer's identity — see `FileSender.transferID`.
    var mtime: Int = 0
}

/// How one file's QUIC attempt ended (stage 2.5), as `FileSender` needs it.
enum QuicRouteResult: Equatable, Sendable {
    case delivered
    /// Here or on the phone: the whole batch stops.
    case cancelled
    /// The attempt failed with a sentence for the user; `fatal` = the link or the phone is gone, so the rest of the batch would only repeat it.
    case failed(String, fatal: Bool)
    /// No session could be had and nothing was sent: the file may still go the WebSocket way if that way can carry it.
    case unavailable
    /// The stream or the connection broke part way (stage 2.7): the phone keeps what it got, and the sender asks again which path the file
    /// takes now: the WebSocket path (link now on the relay) continues from the phone's `have`.
    case linkLost
}

/// Sends one file over a QUIC stream and returns when the phone said it is in its final place (or it could not). BLOCKS the caller (the
/// sender's own queue). `progress` gets the bytes taken so far; `isCancelled` is polled while waiting.
typealias QuicRoute = @Sendable (_ item: OutgoingItem, _ id: String, _ mime: String,
                                 _ progress: @escaping @Sendable (Int64) -> Void,
                                 _ isCancelled: @escaping @Sendable () -> Bool) -> QuicRouteResult

/// Turns what the user dropped (files and/or folders) into a flat, ordered list of files.
enum FileBatchPlanner {
    /// A dropped folder is walked, and a runaway one (a home directory, `node_modules`) must not
    /// queue forever.
    static let maxFiles = 1000

    struct Plan {
        var items: [OutgoingItem] = []
        /// Human-readable reasons something was left out, for the summary notification.
        var problems: [String] = []
    }

    static func plan(urls: [URL], fileManager fm: FileManager = .default) -> Plan {
        var plan = Plan()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]

        for dropped in urls {
            // A symlink the user dropped on purpose is followed; ones found *inside* a folder
            // are skipped below (they can loop, or point outside the tree they were dropped in).
            let url = dropped.resolvingSymlinksInPath()
            let name = url.lastPathComponent
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                plan.problems.append("Couldn't read \(name)")
                continue
            }

            if values.isDirectory == true {
                walk(folder: url, rootName: name, fm: fm, keys: keys, into: &plan)
            } else {
                add(file: url, name: name, dir: nil, size: values.fileSize, values: values, into: &plan)
            }
            if plan.items.count >= maxFiles { break }
        }
        return plan
    }

    private static func walk(folder: URL, rootName: String, fm: FileManager,
                             keys: [URLResourceKey], into plan: inout Plan) {
        let root = folder.standardizedFileURL
        let rootComponents = root.pathComponents
        var found = 0
        var unreadable = 0

        // No `.skipsPackageDescendants`: a package (.app, .pages) is a folder the user expects to
        // arrive whole, so it is sent as a tree like any other.
        guard let walker = fm.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles],
            errorHandler: { _, _ in unreadable += 1; return true }
        ) else {
            plan.problems.append("Couldn't read \(rootName)")
            return
        }

        for case let entry as URL in walker {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)) else {
                unreadable += 1
                continue
            }
            if values.isSymbolicLink == true {
                walker.skipDescendants()
                continue
            }
            if values.isDirectory == true { continue }

            if plan.items.count >= maxFiles {
                plan.problems.append("\(rootName): only the first \(maxFiles) files were queued")
                return
            }
            // Components below the dropped root, minus the file itself.
            let parts = Array(entry.standardizedFileURL.pathComponents.dropFirst(rootComponents.count).dropLast())
            let dir = ([rootName] + parts).joined(separator: "/")
            let before = plan.items.count
            add(file: entry, name: entry.lastPathComponent, dir: dir, size: values.fileSize, values: values, into: &plan)
            if plan.items.count > before { found += 1 }
        }

        if unreadable > 0 { plan.problems.append("\(rootName): \(unreadable) item(s) couldn't be read") }
        if found == 0 && unreadable == 0 && !plan.problems.contains(where: { $0.hasPrefix("\(rootName):") }) {
            plan.problems.append("\(rootName) has no files to send")
        }
    }

    private static func add(file: URL, name: String, dir: String?, size: Int?, values: URLResourceValues,
                            into plan: inout Plan) {
        guard let size, size > 0 else {
            plan.problems.append("\(name) is empty")
            return
        }
        // No size cap here (stage 2.5): a QUIC stream carries any size. Whether a file can go, and how, is decided per file at send time
        // (`FileTransportChoice`), because it depends on the link at that moment.
        // The modification time is part of the transfer's identity (`FileSender.transferID`): it is
        // what keeps a different file of the same name and size from being mistaken for a half-sent
        // one and spliced onto the receiver's partial. It was never filled in, so the id was really
        // `name|size|0|dir`.
        let mtime = Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        plan.items.append(OutgoingItem(url: file, name: name, dir: dir, size: size, mtime: mtime))
    }
}

/// The sender's flow-control window: at most `capacity` chunks unacknowledged at once.
///
/// **Replaces a `DispatchSemaphore`**, and that is the point. libdispatch kills the process when a
/// semaphore is deallocated while its value is below its initial value, and a transfer that ended
/// early (a timeout, a read error, a dropped link) leaves exactly that behind — the *next* send
/// replaced it and crashed the app. A counter behind an `NSCondition` has no such trap, and it can
/// also be *failed*: a nack or a lost connection wakes the waiting sender at once instead of
/// leaving it to sit out the full ack timeout.
///
/// Acks are tracked per chunk, so a duplicate or stray ack is harmless.
final class AckWindow: @unchecked Sendable {
    enum Wait: Equatable {
        case ok
        case timeout
        case failed(String)
    }

    private let cond = NSCondition()
    private let capacity: Int
    private var pending = Set<Int>()
    private var failure: String?

    init(capacity: Int) { self.capacity = max(1, capacity) }

    /// Block until there is room for chunk `seq`, then claim a slot for it.
    func reserve(_ seq: Int, timeout: TimeInterval) -> Wait {
        cond.lock(); defer { cond.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            if let failure { return .failed(failure) }
            if pending.count < capacity {
                pending.insert(seq)
                return .ok
            }
            if !cond.wait(until: deadline) {
                if let failure { return .failed(failure) }
                if pending.count < capacity { pending.insert(seq); return .ok }
                return .timeout
            }
        }
    }

    /// The receiver stored chunk `seq`.
    func acknowledge(_ seq: Int) {
        cond.lock()
        pending.remove(seq)
        cond.broadcast()
        cond.unlock()
    }

    /// Give up on the transfer: wakes every waiter with `reason`. The first reason wins.
    func fail(_ reason: String) {
        cond.lock()
        if failure == nil { failure = reason }
        cond.broadcast()
        cond.unlock()
    }

    /// Wait for every outstanding chunk to be acknowledged — only then has the file really been
    /// stored, which is what makes "sent" a delivery receipt rather than an optimistic guess.
    func drain(timeout: TimeInterval) -> Wait {
        cond.lock(); defer { cond.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            if let failure { return .failed(failure) }
            if pending.isEmpty { return .ok }
            if !cond.wait(until: deadline) {
                if let failure { return .failed(failure) }
                return pending.isEmpty ? .ok : .timeout
            }
        }
    }
}

/// What a finished (or cancelled) batch amounted to, for the one summary notification.
struct BatchResult: Equatable, Sendable {
    struct Failure: Equatable, Sendable {
        let name: String
        let reason: String
    }

    var sent: [String] = []
    var failures: [Failure] = []
    /// Files never attempted because the batch was cancelled or the link died.
    var notSent = 0
    var cancelled = false
    /// Too big for the relay while the phone is away: they paused and go on when the LAN is back (stage 2.8). Not failures.
    var waiting: [OutgoingItem] = []
}

/// Streams local files to the phone in `FileFrame.chunkRawBytes` chunks — the Mac→phone mirror of
/// the phone's `ClipForegroundService.sendAsFile`.
///
/// **NOT `@MainActor`** (the same shape `LanServer` uses): the send loop blocks on an ack window,
/// which must never happen on the main actor, so all of it runs on a private serial queue and the
/// callbacks marshal back out. `ack`/`nack` are lock-guarded rather than queue-hopping — the queue
/// is *blocked* waiting on the window when an ack arrives, so dispatching onto it would deadlock.
///
/// One batch runs at a time and files in it go strictly one after another; a drop that arrives
/// mid-batch is appended to it, so the user sees one bar and gets one summary however many drags
/// it took. Two relay limits shape the pacing, and tripping either drops the connection rather
/// than the frame: the 8 MiB per-peer send buffer (hence the small ack window) and the
/// 120-frames-per-10 s rate limit (hence `relayChunkInterval`). A LAN-direct transfer goes
/// straight to the phone and has neither, so it isn't paced.
final class FileSender: @unchecked Sendable {
    enum Route: Sendable {
        case lan
        case relay
    }

    struct Config: Sendable {
        var ackWindow = 4
        var ackTimeout: TimeInterval = 30
        var relayChunkInterval: TimeInterval = 0.125
        var chunkBytes = FileFrame.chunkRawBytes
        /// After a QUIC stream broke (stage 2.7): how long the rule is asked again for which path the file takes now, and how often. The link
        /// state that decides it (the LAN peer going away, the relay taking over) arrives a little after the stream breaks.
        var linkSettleTimeout: TimeInterval = 20
        var linkSettleInterval: TimeInterval = 0.5

        init() {}
    }

    /// Sends one assembled `file` plaintext on whichever link is up *right now* and reports which
    /// one, or nil when there is none. Called per chunk, so a LAN link that drops mid-file falls
    /// over to the relay (or ends the transfer at once) instead of shouting into the void.
    typealias Transport = @Sendable (Data) -> Route?

    /// Doubts the LAN link (stage 2.11): drops the phone's socket and blocks until the phone has authenticated again (true) or has had its time
    /// (false). Gets the batch's cancel flag.
    typealias RecheckLan = @Sendable (_ isCancelled: @Sendable () -> Bool) -> Bool

    private final class Transfer: @unchecked Sendable {
        let id: String
        let window: AckWindow
        let item: OutgoingItem
        /// 1-based position of the file in the batch.
        let index: Int
        /// Leading chunks the phone says it already holds (from an ack's `have`); guarded by the
        /// sender's lock. Only ever grows.
        var have = 0
        /// Chunks the phone has acknowledged, i.e. *stored* — the last one only once the whole
        /// file is saved. Guarded by the sender's lock. Only ever grows.
        var acked = Set<Int>()
        init(id: String, window: AckWindow, item: OutgoingItem, index: Int) {
            self.id = id; self.window = window; self.item = item; self.index = index
        }

        /// Bytes the phone really has: every acknowledged chunk plus the leading `have` ones it
        /// already held from an earlier attempt. The final chunk is usually short.
        func acknowledgedBytes(chunk: Int) -> Int {
            let count = (item.size + chunk - 1) / chunk
            var done = acked
            if have > 0 { done.formUnion(0..<min(have, count)) }
            return done.reduce(0) { $0 + max(0, min(chunk, item.size - $1 * chunk)) }
        }
    }

    private final class Batch: @unchecked Sendable {
        var items: [OutgoingItem]
        var next = 0
        var cancelled = false
        var transfer: Transfer?
        var totalBytes: Int
        var doneBytes = 0
        /// Files that paused for the LAN so far (stage 2.8); only counted here, for the progress label.
        var waiting = 0
        /// When the last relay chunk left, across files: the relay's rate limit is per connection.
        var lastRelayAt = Date.distantPast
        /// The last progress reported for the file in flight (its index and bytes), so a callback
        /// that arrives late — acks come in on another thread — never moves the bar backwards.
        var lastReportedIndex = 0
        var lastReportedBytes = 0
        let transport: Transport
        /// Which path a file of a given size takes right now (asked per file: the link can change between files). Nil = always the WebSocket path.
        let choose: (@Sendable (Int) -> FileTransportChoice)?
        let quic: QuicRoute?
        let recheckLan: RecheckLan?
        let progress: @Sendable (BatchProgress) -> Void
        let done: @Sendable (BatchResult) -> Void

        init(items: [OutgoingItem], transport: @escaping Transport,
             choose: (@Sendable (Int) -> FileTransportChoice)?, quic: QuicRoute?, recheckLan: RecheckLan?,
             progress: @escaping @Sendable (BatchProgress) -> Void,
             done: @escaping @Sendable (BatchResult) -> Void) {
            self.choose = choose
            self.quic = quic
            self.recheckLan = recheckLan
            self.items = items
            self.totalBytes = items.reduce(0) { $0 + $1.size }
            self.transport = transport
            self.progress = progress
            self.done = done
        }
    }

    private enum ItemOutcome: Equatable {
        case sent
        /// `fatal`: the link or the phone is gone, so trying the rest would only repeat the wait.
        case failed(String, fatal: Bool)
        /// Paused until the phone is back on the LAN (stage 2.8); the next files go on.
        case waiting
    }

    private let config: Config
    private let queue = DispatchQueue(label: "dev.grkn.LinkToMac.filesend")
    private let lock = NSLock()
    private var active: Batch?
    /// Touched on `queue` only.
    private var lanDoubt = LanDoubt()

    init(config: Config = Config()) { self.config = config }

    /// True while a batch is running.
    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        return active != nil
    }

    /// Queue `items` for the phone. If a batch is already running they join it (and the bar's
    /// total grows); otherwise a new batch starts. Closures are those of the batch's first call.
    func send(
        items: [OutgoingItem],
        transport: @escaping Transport,
        choose: (@Sendable (Int) -> FileTransportChoice)? = nil,
        quic: QuicRoute? = nil,
        recheckLan: RecheckLan? = nil,
        progress: @escaping @Sendable (BatchProgress) -> Void,
        done: @escaping @Sendable (BatchResult) -> Void
    ) {
        guard !items.isEmpty else { return }
        lock.lock()
        if let batch = active {
            batch.items += items
            batch.totalBytes += items.reduce(0) { $0 + $1.size }
            lock.unlock()
            return
        }
        let batch = Batch(items: items, transport: transport, choose: choose, quic: quic, recheckLan: recheckLan, progress: progress, done: done)
        active = batch
        lock.unlock()
        queue.async { [self] in run(batch) }
    }

    /// Stop after the chunk in flight; files not yet started are dropped.
    func cancel() {
        lock.lock()
        let batch = active
        batch?.cancelled = true
        let window = batch?.transfer?.window
        lock.unlock()
        window?.fail("Cancelled")
    }

    /// The phone stored chunk `seq` of `id`; `have`, when it sends one, is how many leading chunks
    /// it already holds from an earlier attempt at the same file. Safe from any thread.
    func ack(id: String, seq: Int, have: Int? = nil) {
        lock.lock()
        let batch = active
        let transfer = batch?.transfer?.id == id ? batch?.transfer : nil
        if let transfer, let have, have > transfer.have { transfer.have = have }
        transfer?.acked.insert(seq)
        let acknowledged = transfer?.acknowledgedBytes(chunk: config.chunkBytes)
        let window = transfer?.window
        lock.unlock()
        window?.acknowledge(seq)
        // The bar is what the phone has *stored*, not what was handed to the socket: handing a chunk
        // over only queues it behind the upload, which on a slow uplink takes many seconds.
        if let batch, let transfer, let acknowledged {
            report(batch, transfer.item, index: transfer.index, sent: acknowledged)
        }
    }

    /// The transfer id for a file: **deterministic**, so sending the same file again reuses it —
    /// which is what lets the phone recognise a retry and report what it already has (resume)
    /// with no UI at all. The key is name, size, modification time and folder: an edited file
    /// changes size or mtime and so starts fresh. (An edit that preserves both is undetectable.)
    static func transferID(for item: OutgoingItem) -> String {
        let key = "\(item.name)|\(item.size)|\(item.mtime)|\(item.dir ?? "")"
        return SHA256.hash(data: Data(key.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private func currentHave(_ batch: Batch) -> Int {
        lock.lock(); defer { lock.unlock() }
        return batch.transfer?.have ?? 0
    }

    /// The phone could not store `id` — fail it now rather than after the ack timeout.
    func nack(id: String, reason: String?) {
        lock.lock()
        let window = active?.transfer?.id == id ? active?.transfer?.window : nil
        lock.unlock()
        window?.fail(reason ?? "Your phone couldn't save it")
    }

    /// The link went away under the file in flight (a socket write failed).
    func failActive(_ reason: String) {
        lock.lock()
        let window = active?.transfer?.window
        lock.unlock()
        window?.fail(reason)
    }

    // MARK: - Run loop

    private func run(_ batch: Batch) {
        var result = BatchResult()
        var stopped = false

        while true {
            lock.lock()
            if batch.cancelled || stopped || batch.next >= batch.items.count {
                result.cancelled = batch.cancelled
                result.notSent = (batch.cancelled || stopped) ? batch.items.count - batch.next : 0
                // Cleared under the same lock `send` appends under, so a drop racing the end of
                // the batch either lands in it or starts a fresh one — never falls between.
                active = nil
                lock.unlock()
                break
            }
            let item = batch.items[batch.next]
            batch.next += 1
            let index = batch.next
            lock.unlock()

            let outcome = sendOne(item, index: index, batch: batch)

            lock.lock()
            batch.doneBytes += item.size
            batch.transfer = nil
            let cancelled = batch.cancelled
            lock.unlock()

            switch outcome {
            case .sent:
                result.sent.append(item.name)
            case let .failed(reason, fatal):
                if !cancelled { result.failures.append(.init(name: item.name, reason: reason)) }
                if fatal { stopped = true }
            case .waiting:
                // A cancel that raced the pause wins: the user asked for nothing more to be sent.
                if cancelled { break }
                result.waiting.append(item)
                lock.lock(); batch.waiting += 1; lock.unlock()
            }
        }
        batch.done(result)
    }

    private func sendOne(_ item: OutgoingItem, index: Int, batch: Batch) -> ItemOutcome {
        // Which path this file takes (stage 2.5; the rule is `FileTransportChoice`, asked now because the link can change between files).
        if let choose = batch.choose {
            switch choose(item.size) {
            case .quic:
                if let quic = batch.quic {
                    let tooBigForWS = item.size > FileFrame.maxTransferBytes
                    let first = sendOverQuic(item, index: index, batch: batch, quic: quic)
                    switch first {
                    case let .done(outcome): return outcome
                    case .unavailable where !tooBigForWS: break   // no session could be had: the WebSocket path can still carry it
                    case .unavailable, .linkLost:
                        // (A file only QUIC can carry gets here without a session too, stage 2.8: right after the LAN comes back the link state can
                        // be stale for a moment, and there is no other path to try.)
                        // Stage 2.7: the stream broke part way. The phone keeps what it got; which path is right NOW decides what happens.
                        switch settleAfterBreak(item, batch: batch, choose: choose) {
                        case .ws: break   // the link is on the relay: this file continues over the WebSocket path, from the phone's `have`
                        case .quic:
                            // Still looks like the LAN: one more QUIC attempt (it opens a new session and resumes), then give up.
                            switch sendOverQuic(item, index: index, batch: batch, quic: quic) {
                            case let .done(outcome): return outcome
                            case .unavailable, .linkLost:
                                if choose(item.size) == .waitForLan { return .waiting }
                                if tooBigForWS, waitsAfterDoubt(item, index: index, batch: batch) { return .waiting }
                                if first == .unavailable { return .failed("\(item.name) needs your phone on the same Wi-Fi", fatal: false) }
                                return .failed("Lost the connection to your phone", fatal: true)
                            }
                        case .waitForLan:
                            return .waiting
                        case .tooLarge:
                            return .failed("\(item.name) is too large", fatal: false)
                        case .cancelled:
                            return .failed("Cancelled", fatal: false)
                        }
                    }
                }
                if item.size > FileFrame.maxTransferBytes { return .failed("\(item.name) needs your phone on the same Wi-Fi", fatal: false) }
            case .waitForLan:
                return .waiting
            case .tooLarge:
                return .failed("\(item.name) is too large", fatal: false)
            case .ws:
                break
            }
        }
        if item.size > FileFrame.maxTransferBytes { return .failed("\(item.name) is too large", fatal: false) }
        guard let handle = try? FileHandle(forReadingFrom: item.url) else {
            return .failed("Couldn't open \(item.name)", fatal: false)
        }
        defer { try? handle.close() }

        let chunk = config.chunkBytes
        let count = (item.size + chunk - 1) / chunk
        let id = Self.transferID(for: item)
        let window = AckWindow(capacity: config.ackWindow)
        let mime = Self.mimeType(for: item.url)

        lock.lock()
        batch.transfer = Transfer(id: id, window: window, item: item, index: index)
        let cancelledEarly = batch.cancelled
        lock.unlock()
        if cancelledEarly { return .failed("Cancelled", fatal: false) }

        report(batch, item, index: index, sent: 0)

        var seq = 0
        while seq < count {
            // Resume: the phone's acks say how many leading chunks it already holds. Jump over
            // them (clamped so the last chunk is always sent — that is what completes the file
            // and earns the final ack). Chunks already in the window when the first ack lands
            // are simply re-sent; that costs at most `ackWindow` chunks.
            let have = min(currentHave(batch), count - 1)
            if seq < have {
                try? handle.seek(toOffset: UInt64(have) * UInt64(chunk))
                seq = have
                report(batch, item, index: index, sent: min(item.size, have * chunk))
                continue
            }
            switch window.reserve(seq, timeout: config.ackTimeout) {
            case .ok: break
            case .timeout: return .failed("Your phone stopped responding", fatal: true)
            case let .failed(reason): return .failed(reason, fatal: reason != "Cancelled" && Self.isLinkFailure(reason))
            }
            guard let data = try? handle.read(upToCount: chunk), !data.isEmpty else {
                return .failed("\(item.name) changed while sending", fatal: false)
            }
            // Pace by where the *previous* chunk went: the relay's rate limit is per connection,
            // and a LAN chunk costs it nothing.
            let wait = config.relayChunkInterval - Date().timeIntervalSince(batch.lastRelayAt)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }

            let payload = FileFrame.payload(
                mime: mime, bytes: data, name: item.name, dir: item.dir,
                disp: FileFrame.dispSave, id: id, seq: seq, count: count
            )
            guard let route = batch.transport(payload) else {
                return .failed("Lost the connection to your phone", fatal: true)
            }
            if route == .relay { batch.lastRelayAt = Date() }
            // No progress report here: the chunk is only *queued* behind the upload. The bar moves
            // when the phone acknowledges it (`ack`), so it can't read 100% while the file is
            // still on its way.
            seq += 1
        }

        switch window.drain(timeout: config.ackTimeout) {
        case .ok:
            report(batch, item, index: index, sent: item.size)
            return .sent
        case .timeout: return .failed("Your phone stopped responding", fatal: true)
        case let .failed(reason): return .failed(reason, fatal: reason != "Cancelled" && Self.isLinkFailure(reason))
        }
    }

    private enum QuicAttempt: Equatable {
        case done(ItemOutcome)
        case unavailable
        case linkLost
    }

    private enum Settled { case ws, quic, waitForLan, tooLarge, cancelled }

    /// After a QUIC stream broke: asks the transport rule again, every `linkSettleInterval` for at most `linkSettleTimeout`, until it names
    /// something other than QUIC (the link state moves a little after the stream breaks). Still QUIC when the time is up: `.quic`.
    private func settleAfterBreak(_ item: OutgoingItem, batch: Batch, choose: @Sendable (Int) -> FileTransportChoice) -> Settled {
        let deadline = Date().addingTimeInterval(config.linkSettleTimeout)
        while true {
            lock.lock(); let cancelled = batch.cancelled; lock.unlock()
            if cancelled { return .cancelled }
            switch choose(item.size) {
            case .ws: return .ws
            case .waitForLan: return .waitForLan
            case .tooLarge: return .tooLarge
            case .quic: break
            }
            if Date() >= deadline { return .quic }
            Thread.sleep(forTimeInterval: config.linkSettleInterval)
        }
    }

    /// Two QUIC attempts failed although the link still reads LAN: has it rechecked and says whether the file waits (`LanDoubt`, stage 2.11).
    private func waitsAfterDoubt(_ item: OutgoingItem, index: Int, batch: Batch) -> Bool {
        guard let recheck = batch.recheckLan else { return false }
        let cancelled: @Sendable () -> Bool = { [self] in
            lock.lock(); defer { lock.unlock() }
            return batch.cancelled
        }
        let answered = recheck(cancelled)
        if cancelled() { return false }
        lock.lock()
        let reached = batch.lastReportedIndex == index ? batch.lastReportedBytes : 0
        lock.unlock()
        return lanDoubt.mayWait(id: Self.transferID(for: item), reached: Int64(reached), answered: answered)
    }

    /// One file over QUIC.
    private func sendOverQuic(_ item: OutgoingItem, index: Int, batch: Batch, quic: QuicRoute) -> QuicAttempt {
        let id = Self.transferID(for: item)
        report(batch, item, index: index, sent: 0)
        let result = quic(
            item, id, Self.mimeType(for: item.url),
            { [self] bytes in
                // What the stack has taken is not what the phone has stored: the bar never reads 100% before the phone's receipt.
                report(batch, item, index: index, sent: Int(max(0, min(bytes, Int64(item.size) - 1))))
            },
            { [self] in
                lock.lock(); defer { lock.unlock() }
                return batch.cancelled
            }
        )
        switch result {
        case .delivered:
            report(batch, item, index: index, sent: item.size)
            return .done(.sent)
        case .cancelled:
            // Cancelled on the phone (stage 2.9) looks the same as cancelled here: it means the whole batch, or a folder of 50 files would
            // have to be cancelled 50 times.
            lock.lock(); batch.cancelled = true; lock.unlock()
            return .done(.failed("Cancelled", fatal: false))
        case let .failed(reason, fatal): return .done(.failed(reason, fatal: fatal))
        case .unavailable: return .unavailable
        case .linkLost: return .linkLost
        }
    }

    /// A nack names a problem with one file (the phone is fine and the next file may work); a
    /// dead link is a problem with all of them.
    private static func isLinkFailure(_ reason: String) -> Bool {
        reason.hasPrefix("Lost the connection") || reason.hasPrefix("Your phone stopped")
    }

    private func report(_ batch: Batch, _ item: OutgoingItem, index: Int, sent: Int) {
        lock.lock()
        if index == batch.lastReportedIndex, sent < batch.lastReportedBytes {
            lock.unlock()
            return
        }
        batch.lastReportedIndex = index
        batch.lastReportedBytes = sent
        let progress = BatchProgress(
            currentName: item.name, currentDone: sent, currentTotal: item.size,
            index: index, count: batch.items.count,
            doneBytes: batch.doneBytes + sent, totalBytes: batch.totalBytes, waiting: batch.waiting
        )
        lock.unlock()
        batch.progress(progress)
    }

    /// Best-effort content type from the path extension; the phone only uses it to label the file
    /// and to pick a viewer, so an unknown type falling back to octet-stream is harmless.
    static func mimeType(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
