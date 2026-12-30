import Foundation

/// Where one volume's numbers come from. A protocol so tests give the rules any disk they like.
protocol QuicVolumeProbe: Sendable {
    /// The volume holding `url` (or, when `url` does not exist yet, the nearest existing parent). Nil when it cannot be read.
    func volume(at url: URL) -> QuicFileReceiverRules.Volume?
}

/// The real disk: `volumeIdentifierKey` says which volume, `volumeAvailableCapacityForImportantUsageKey` how much a download may use
/// (it counts space macOS can purge, which is what "free" means to the user).
struct SystemVolumeProbe: QuicVolumeProbe {
    func volume(at url: URL) -> QuicFileReceiverRules.Volume? {
        var probe = url
        // The save folder may not exist yet (it is created with the first file): ask its nearest existing parent.
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        guard let values = try? probe.resourceValues(forKeys: [.volumeIdentifierKey, .volumeAvailableCapacityForImportantUsageKey]),
              let identifier = values.volumeIdentifier, let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return .init(id: String(describing: identifier), free: free)
    }
}

/// The disk half of receiving a file over QUIC (stage 2.4): the `.qpart` files, the resume point, the free-space check, the final move.
///
/// The partial file lives in `~/Library/Application Support/LinkToMac/inbox/` (not in the temporary folder the WebSocket path uses:
/// macOS may empty that while a transfer sleeps) and is excluded from Time Machine. Its name is `<id>.qpart`; the id is checked
/// (`QuicFileReceiverRules`) before it is ever used as a name, which is why a peer cannot steer a path with it.
///
/// Everything runs on one private serial queue, so a slow disk (a copy to an external volume can take a minute) never blocks the QUIC
/// listener's queue, and the answers come back on that queue too: callers hop where they need to be. Foundation only (compiled into
/// `LinkToMacTests`).
final class QuicFileInbox: @unchecked Sendable {
    /// Identifies ONE accepted transfer. An id can be offered again after an abandon (a retry), so a late call of the old stream must not
    /// touch the new one: every call carries the ticket, and one that does not match is ignored.
    struct Ticket: Equatable, Sendable {
        let id: String
        let serial: UInt64
    }

    enum OfferResult: Equatable, Sendable {
        case accepted(have: Int64, ticket: Ticket)
        case refused(QuicFileStream.WireError)
    }

    enum WriteResult: Equatable, Sendable {
        case ok
        /// More bytes than the header promised: the transfer is dropped and its `.qpart` deleted. Answer `size`.
        case overflow
        /// The disk refused: the transfer is dropped, the `.qpart` is kept (it may resume). Answer `write`.
        case failed
    }

    enum FinishResult: Equatable, Sendable {
        /// The file is in its final place.
        case saved(URL)
        case failed(QuicFileStream.WireError)
    }

    private final class Active {
        let header: QuicFileStream.Header
        let ticket: Ticket
        let file: URL
        let handle: FileHandle
        let expected: Int64
        var received: Int64 = 0
        init(header: QuicFileStream.Header, ticket: Ticket, file: URL, handle: FileHandle, expected: Int64) {
            self.header = header
            self.ticket = ticket
            self.file = file
            self.handle = handle
            self.expected = expected
        }
    }

    /// Puts the finished `.qpart` into the save folder and returns where it ended up. A parameter so a test can make it slow or failing; the
    /// real one is `FileDropStore.moveIn` (a rename on one volume, a copy + delete across volumes).
    typealias Mover = @Sendable (_ file: URL, _ folder: URL, _ header: QuicFileStream.Header) throws -> URL

    static let systemMover: Mover = { file, folder, header in
        try FileDropStore.moveIn(file, to: folder, preferredName: header.name, dir: header.dir, mime: header.mime)
    }

    private let directory: URL
    private let destination: @Sendable () -> URL
    private let probe: QuicVolumeProbe
    private let mover: Mover
    private let queue = DispatchQueue(label: "dev.grkn.LinkToMac.quic.files")
    /// The move runs here, NOT on `queue`: copying 2 GB to another disk takes minutes, and the writes of a second transfer must not wait for it.
    private let moveQueue = DispatchQueue(label: "dev.grkn.LinkToMac.quic.files.move", qos: .utility, attributes: .concurrent)
    private var active: [String: Active] = [:]
    private var nextSerial: UInt64 = 1

    private let lock = NSLock()
    private var activeCount = 0
    private var activeIds = Set<String>()
    private var _claimWSPartial: (@Sendable (String) -> WSClaim)?

    /// - Parameters:
    ///   - directory: where the `.qpart` files live; created on first use.
    ///   - destination: the save folder, read at the moment a file is offered and again when it is moved.
    init(directory: URL = QuicFileInbox.defaultDirectory, destination: @escaping @Sendable () -> URL,
         probe: QuicVolumeProbe = SystemVolumeProbe(), mover: @escaping Mover = QuicFileInbox.systemMover) {
        self.directory = directory
        self.destination = destination
        self.probe = probe
        self.mover = mover
    }

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("LinkToMac", isDirectory: true).appendingPathComponent("inbox", isDirectory: true)
    }

    /// True while a file is being received. The QUIC server reads it so a long move to another disk (no bytes flow meanwhile) does not
    /// make the session look idle. Callable from any thread.
    var hasActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeCount > 0
    }

    private func setActiveCount() {
        lock.lock()
        activeCount = active.count
        activeIds = Set(active.keys)
        lock.unlock()
    }

    /// True while THIS id is being received over QUIC. Callable from any thread (the WebSocket inbox asks before it takes a partial over).
    func isActive(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeIds.contains(id)
    }

    /// What this inbox asks the WebSocket inbox when an offer arrives (stage 2.7): is there a half-received WebSocket transfer of this id,
    /// and may it be taken over? Set once by `RelayClient.connectQuicInbox`; the closure runs on this inbox's queue and may block briefly
    /// (it hops to the main actor), which is fine because nothing on the main actor waits for this queue.
    func setWSPartialClaim(_ claim: (@Sendable (String) -> WSClaim)?) {
        lock.lock()
        _claimWSPartial = claim
        lock.unlock()
    }

    private var claimWSPartial: (@Sendable (String) -> WSClaim)? {
        lock.lock()
        defer { lock.unlock() }
        return _claimWSPartial
    }

    // MARK: offer

    /// Decides on a header and, when it is accepted, opens (or cuts) the `.qpart`. `completion` runs on the inbox's queue.
    func offer(_ header: QuicFileStream.Header, completion: @escaping @Sendable (OfferResult) -> Void) {
        queue.async { [self] in completion(offerNow(header)) }
    }

    private func offerNow(_ header: QuicFileStream.Header) -> OfferResult {
        let fm = FileManager.default
        // Checked before anything touches the disk with this id.
        guard QuicFileStream.isId(header.id) else { return .refused(.badId) }
        let file = directory.appendingPathComponent("\(header.id).qpart")
        do {
            try prepareDirectory()
        } catch {
            return .refused(.write)
        }

        // Stage 2.7: a half-received WebSocket transfer of this id is taken over (its file becomes the `.qpart`, cut at the last whole chunk);
        // one that is still being written right now is not ours to take, so the phone is told `busy` and retries.
        if let claim = claimWSPartial {
            switch claim(header.id) {
            case .none: break
            case .busy: return .refused(.busy)
            case let .released(url, chunks):
                if fm.fileExists(atPath: file.path) { try? fm.removeItem(at: url) }   // a `.qpart` already exists: it is the better partial
                else if !adopt(url, as: file, chunks: chunks) { return .refused(.write) }
            }
        }
        let existing = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
        let partialVolume = probe.volume(at: directory) ?? .init(id: "unknown", free: .max)
        // A volume that cannot be read is assumed to be the same one and to have room: the move itself then reports a real problem.
        let destinationVolume = probe.volume(at: destination()) ?? partialVolume

        let decision = QuicFileReceiverRules.decide(
            header: header, activeIds: Set(active.keys), existingLength: existing?.int64Value,
            partial: partialVolume, destination: destinationVolume)
        guard case let .accept(have, reuse) = decision else {
            if case let .refuse(code) = decision { return .refused(code) }
            return .refused(.write)
        }

        do {
            let handle: FileHandle
            if reuse {
                handle = try FileHandle(forUpdating: file)
                try handle.truncate(atOffset: UInt64(have))
                try handle.seek(toOffset: UInt64(have))
            } else {
                try? fm.removeItem(at: file)
                guard fm.createFile(atPath: file.path, contents: nil) else { return .refused(.write) }
                handle = try FileHandle(forWritingTo: file)
            }
            let ticket = Ticket(id: header.id, serial: nextSerial)
            nextSerial += 1
            writeSidecar(header)
            active[header.id] = Active(header: header, ticket: ticket, file: file, handle: handle, expected: header.size - have)
            setActiveCount()
            return .accepted(have: have, ticket: ticket)
        } catch {
            return .refused(.write)
        }
    }

    /// Makes a WebSocket partial the `.qpart` of the same id (a rename, a copy when the folders are on different volumes) and cuts it at the
    /// last whole chunk the WebSocket path had in a row (`CrossResume.bytes`): whatever lies beyond may have gaps. False when it cannot be done.
    private func adopt(_ url: URL, as file: URL, chunks: Int) -> Bool {
        let fm = FileManager.default
        do {
            try fm.moveItem(at: url, to: file)
            let handle = try FileHandle(forUpdating: file)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(CrossResume.bytes(fromChunks: chunks)))
            return true
        } catch {
            try? fm.removeItem(at: file)
            return false
        }
    }

    /// Creates the inbox folder and keeps it out of Time Machine. Done on every use: a user (or a clean-up tool) can remove the flag.
    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    // MARK: body

    /// Appends `data` (the listener collects at least 1 MiB per call, except for the last piece). `completion` runs on the inbox's queue.
    func write(_ ticket: Ticket, _ data: Data, completion: @escaping @Sendable (WriteResult) -> Void) {
        queue.async { [self] in
            guard let transfer = active[ticket.id], transfer.ticket == ticket else { return completion(.failed) }
            if transfer.received + Int64(data.count) > transfer.expected {
                drop(transfer, deleteFile: true)
                return completion(.overflow)
            }
            do {
                try transfer.handle.write(contentsOf: data)
                transfer.received += Int64(data.count)
                completion(.ok)
            } catch {
                drop(transfer, deleteFile: false)
                completion(.failed)
            }
        }
    }

    /// The sender closed its side: check the length, flush, move the file into the save folder. `.saved` comes only AFTER the move,
    /// because that answer is what lets the phone say "sent".
    func finish(_ ticket: Ticket, completion: @escaping @Sendable (FinishResult) -> Void) {
        queue.async { [self] in
            guard let transfer = active[ticket.id], transfer.ticket == ticket else { return completion(.failed(.write)) }
            if QuicFileStream.finishVerdict(expected: transfer.expected, received: transfer.received) != .ok {
                drop(transfer, deleteFile: true)
                return completion(.failed(.size))
            }
            do {
                try transfer.handle.synchronize()
                try transfer.handle.close()
            } catch {
                drop(transfer, deleteFile: false)
                return completion(.failed(.write))
            }
            // The slot STAYS until the move is over: a copy to another disk moves no byte over the connection for as long as it takes, and
            // `hasActive` is what keeps the session from being ended as idle meanwhile (found on a device: a 2 GB file copied to an external
            // disk, the session was ended 20 s after the last byte and the phone saw a broken transfer although the file was saved).
            let header = transfer.header, file = transfer.file, folder = destination(), mover = mover
            moveQueue.async { [self] in
                let result: FinishResult
                do {
                    result = .saved(try mover(file, folder, header))
                } catch {
                    // The `.qpart` stays: a retry of the same file resumes from it (and finds the whole file there).
                    result = .failed(.write)
                }
                queue.async { [self] in
                    if active[ticket.id]?.ticket == ticket {
                        if case .saved = result { removeSidecar(ticket.id) }
                        active[ticket.id] = nil
                        setActiveCount()
                    }
                    completion(result)
                }
            }
        }
    }

    /// The stream or the connection went away: free the slot, KEEP the `.qpart` for a resume.
    func abandon(_ ticket: Ticket) {
        queue.async { [self] in
            guard let transfer = active[ticket.id], transfer.ticket == ticket else { return }
            drop(transfer, deleteFile: false)
        }
    }

    private func drop(_ transfer: Active, deleteFile: Bool) {
        try? transfer.handle.close()
        if deleteFile {
            try? FileManager.default.removeItem(at: transfer.file)
            removeSidecar(transfer.ticket.id)
        }
        if active[transfer.ticket.id]?.ticket == transfer.ticket { active[transfer.ticket.id] = nil }
        setActiveCount()
    }

    // MARK: scan (stage 2.6)

    /// A half-received file that is still worth resuming: what the scan found on disk after a restart.
    struct Partial: Equatable, Sendable {
        let id: String
        /// How many bytes the `.qpart` holds (its length).
        let size: Int64
        /// Its modification time: the last time bytes were written.
        let lastWrite: Date
        /// From the sidecar (stage 2.9); nil when there is none (a partial of an older build).
        var name: String?
        var dir: String?
        /// The whole file's size.
        var total: Int64?
    }

    struct ScanResult: Equatable, Sendable {
        /// Expired partials that were deleted.
        var removed: Int
        /// The ones left, newest first. A transfer that is running right now is not in the list.
        var partials: [Partial]
    }

    /// Looks at the inbox folder (run at launch, the one place the in-memory picture is rebuilt from the disk): only `<id>.qpart` with a real id
    /// (`^[0-9a-f]{8}$`) is recognised, everything else in the folder is left alone (never deleted, never listed). A recognised partial nobody
    /// wrote to for longer than `QuicFileReceiverRules.staleAge` (6 h; exactly 6 h is still kept) is deleted; the rest are returned. A transfer
    /// that is running is neither deleted nor listed. An `<id>.json` whose `.qpart` is gone is removed too. **Nothing else deletes a partial silently**: a failed or cut-off transfer keeps its file.
    func scan(now: Date = Date(), completion: (@Sendable (ScanResult) -> Void)? = nil) {
        queue.async { [self] in
            let fm = FileManager.default
            let cutoff = now.addingTimeInterval(-QuicFileReceiverRules.staleAge)
            var result = ScanResult(removed: 0, partials: [])
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
            for item in items {
                let name = item.lastPathComponent
                guard name.hasSuffix(".qpart") else { continue }
                let id = String(name.dropLast(".qpart".count))
                guard QuicFileStream.isId(id), active[id] == nil else { continue }
                guard let values = try? item.resourceValues(forKeys: Set(keys)), let modified = values.contentModificationDate else { continue }
                if modified < cutoff {
                    if (try? fm.removeItem(at: item)) != nil { result.removed += 1 }
                } else {
                    let about = readSidecar(id)
                    result.partials.append(Partial(id: id, size: Int64(values.fileSize ?? 0), lastWrite: modified,
                                                   name: about?.name, dir: about?.dir, total: about?.size))
                }
            }
            // A description without its file: expired above, or finished by the WebSocket path, which only knows the `.qpart`.
            for item in items where item.pathExtension == "json" {
                let id = item.deletingPathExtension().lastPathComponent
                guard item.lastPathComponent == "\(id).json", QuicFileStream.isId(id), active[id] == nil,
                      !fm.fileExists(atPath: directory.appendingPathComponent("\(id).qpart").path) else { continue }
                try? fm.removeItem(at: item)
            }
            result.partials.sort { ($0.lastWrite, $1.id) > ($1.lastWrite, $0.id) }
            completion?(result)
        }
    }

    // MARK: what a partial is (stage 2.9)

    /// `<id>.json` next to the `.qpart`: what the list of incomplete files shows. A resume never reads it (the new offer says everything).
    private struct Sidecar: Codable {
        let name: String
        let dir: String?
        let size: Int64
        let mtime: Int64
    }

    private func sidecar(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }

    /// Best effort: without it the partial is listed without a name, nothing else depends on it.
    private func writeSidecar(_ header: QuicFileStream.Header) {
        let about = Sidecar(name: header.name, dir: header.dir, size: header.size, mtime: header.mtime)
        try? JSONEncoder().encode(about).write(to: sidecar(header.id), options: .atomic)
    }

    private func readSidecar(_ id: String) -> Sidecar? {
        guard let data = try? Data(contentsOf: sidecar(id)) else { return nil }
        return try? JSONDecoder().decode(Sidecar.self, from: data)
    }

    private func removeSidecar(_ id: String) { try? FileManager.default.removeItem(at: sidecar(id)) }

    /// Deletes a partial because the user asked. `completion(false)`: there is none, or it is being received right now (over QUIC; the caller
    /// has to know about the WebSocket path, see `RelayClient.clearPartial`).
    func discard(_ id: String, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard QuicFileStream.isId(id), active[id] == nil else { return completion(false) }
            let removed = (try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).qpart"))) != nil
            if removed { removeSidecar(id) }
            completion(removed)
        }
    }
}

/// What the QUIC inbox learns when it asks the WebSocket inbox about an id (stage 2.7).
enum WSClaim: Equatable, Sendable {
    /// Nothing half-received over the WebSocket path for this id (or nothing to take).
    case none
    /// It is being written right now: not ours to take.
    case busy
    /// A quiet partial: this file holds `chunks` leading chunks in a row; the caller owns the file from now on.
    case released(URL, chunks: Int)
}

/// What the WebSocket inbox asks the QUIC inbox (stage 2.7): is there a QUIC partial of this id that nobody is writing, so a WebSocket
/// transfer may continue in it?
protocol QuicPartialBridge: AnyObject, Sendable {
    func idleQpart(id: String) -> (url: URL, length: Int64)?
}

extension QuicFileInbox: QuicPartialBridge {
    /// The `<id>.qpart` of a partial that is not being received over QUIC right now, with its length; nil for an id that is not eight lower-case
    /// hex digits (the id becomes a file name), a missing file or a running transfer.
    func idleQpart(id: String) -> (url: URL, length: Int64)? {
        guard QuicFileStream.isId(id), !isActive(id) else { return nil }
        let url = directory.appendingPathComponent("\(id).qpart")
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return nil }
        return (url, size.int64Value)
    }
}

