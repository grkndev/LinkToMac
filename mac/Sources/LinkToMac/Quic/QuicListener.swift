import Foundation
import Network
import os
import Security

// The Mac's QUIC server (plan stage 1.6): Network.framework glue (`QuicListener`) and the driver that joins it to the pure rules
// (`QuicServer` + `QuicSession`).
//
// Everything below is shaped by what stages 0.3–0.5 measured; none of it is obvious from the API:
//  - the listener gets ONLY `newConnectionGroupHandler` (setting `newConnectionHandler` too makes it fail to start with EINVAL);
//    streams arrive through `group.newConnectionHandler`, and a stream's identifier is readable once it is `.ready`;
//  - `group.cancel()` does NOT make the peer see the connection close (it still looked open 45 s later), so a refusal or an end
//    is said in-band first (`NO\n` / `END\n` on the session stream) and the peer closes by itself; our own cancel only frees our side;
//  - datagrams come from `group.extract(connectionTo:using:)` with an `isDatagram` option, read with `receiveMessage`; the group-level
//    `send(content:to:message:)` / `setReceiveHandler` pair silently loses every packet;
//  - Network.framework never hands out new stream credit, so the limit is raised by hand as streams finish (`StreamCredit`), and every
//    finished stream must be `cancel()`led or its memory is never released.
//
// Logging: states and fixed words only. Never a token, fingerprint, port, session id or address.

private let quicLog = Logger(subsystem: "dev.grkn.LinkToMac", category: "quic")

/// A file on its way in over QUIC (stage 2.9). `key` is the same for one accepted transfer from its first report to its end.
struct QuicFileProgress: Equatable, Sendable {
    let key: UInt64
    let name: String
    let done: Int64
    let size: Int64
}

/// Called on the listener's queue.
protocol QuicListenerDelegate: AnyObject {
    func quicListenerReady(port: Int)
    func quicListenerFailed()
    /// A QUIC connection reached the listener. False: it is closed at once.
    func quicConnectionArrived(_ conn: Int) -> Bool
    /// The first stream of `conn` produced its first bytes (up to 32 of them: the token).
    func quicSessionStream(_ conn: Int, token: [UInt8], isBidirectional: Bool)
    func quicConnectionLost(_ conn: Int)
    /// Bytes, a stream or a datagram moved on the authenticated session.
    func quicActivity()
    /// A complete line on the authenticated session stream.
    func quicSessionLine(_ conn: Int, _ line: String)
    func quicDatagram(_ conn: Int, _ data: Data)
    /// A whole frame of the phone's screen, in the order the streams ended (stage 3.4).
    func quicVideoFrame(_ frame: VideoFrame)
    /// A file received over QUIC is in its final place (stage 2.4).
    func quicFileSaved(_ url: URL)
    /// A received file could not be written (the phone was told `write`). Not called for a transfer that merely broke off.
    func quicFileFailed()
    /// A file is arriving: once when it is accepted (`done` = what was already there), then at most four times a second, and when all is there.
    func quicFileProgress(_ progress: QuicFileProgress)
    /// The transfer reported under this key is over, however it ended. Exactly once per key.
    func quicFileEnded(_ key: UInt64)
}

final class QuicListener: @unchecked Sendable {
    struct Options: Sendable {
        /// Tried first; if the port is taken a free one is used and reported with the offer. 0 = any.
        var preferredPort: UInt16 = 53125
        /// Also the headroom of the credit raised as streams finish (`StreamCredit.limit`).
        var initialMaxStreamsUnidirectional = StreamCredit.headroom
        var initialMaxStreamsBidirectional = 100
        /// Off only to show what happens without it (stage 0.5 finding 14).
        var raiseStreamCredit = true
        /// Sets up the DATAGRAM flow of each authenticated connection (the debug echo; later the audio).
        var datagrams = false
    }

    /// One accepted connection group.
    private final class Peer: @unchecked Sendable {
        let id: Int
        let group: NWConnectionGroup
        var firstStream: NWConnection?
        var firstStreamIsBidirectional = false
        var sessionStream: NWConnection?
        var authenticated = false
        var gone = false
        var completedUni = 0
        var completedBi = 0
        var datagramFlow: NWConnection?
        /// Every stream connection that is not finished yet (cancelled together with the group: see `release`).
        var openStreams: [ObjectIdentifier: NWConnection] = [:]
        /// The file streams still being received (stage 2.4): when the connection goes, each is abandoned so its slot frees.
        var fileStates: [ObjectIdentifier: StreamState] = [:]
        init(id: Int, group: NWConnectionGroup) {
            self.id = id
            self.group = group
        }
    }

    private enum Role { case pending, sessionCandidate, session, data, file, video, refused }

    /// Where one received file is (stage 2.4): the header is read, the inbox decides, the body is written, the file is moved, the answer goes out.
    private enum FilePhase { case header, offering, body, finishing, done }

    /// The per-stream reading state, owned by that stream's receive loop.
    private final class StreamState: @unchecked Sendable {
        let conn: NWConnection
        var role: Role
        var isBidirectional = true
        var buffer = Data()
        var channelKnown = false
        var started = false
        var finished = false
        // File streams only.
        var filePhase = FilePhase.header
        var fileDecoder = QuicFileStream.HeaderDecoder()
        var fedBytes = 0
        var fileTicket: QuicFileInbox.Ticket?
        var fileHeader: QuicFileStream.Header?
        /// Bytes on disk, `have` included, and when that was last reported (stage 2.9). `fileKey` is set while the owner shows this transfer.
        var fileDone: Int64 = 0
        var fileReportedNs: UInt64 = 0
        var fileKey: UInt64?
        /// The user cancelled while the inbox was still deciding: answered as soon as it has.
        var fileCancelled = false
        /// The sender closed its side (or the stream failed): no more bytes will come.
        var peerEnded = false
        /// The stream ended with an ERROR (the connection was lost), not with the sender's FIN. A transfer that broke off is not a finished
        /// short file: its `.qpart` must survive for a resume, whereas a FIN that arrives early is a protocol violation (`size`).
        var peerFailed = false
        /// Video streams only: set once the header is read, and what it says. The frame is handed on when its last byte is there.
        var videoHeader: VideoStream.Header?
        var videoDelivered = false
        /// An asynchronous step (the inbox answering, a write) is running: the receive loop must not ask for more bytes meanwhile. That is
        /// the back pressure: unread bytes stay in QUIC's flow-control window and slow the phone down.
        var paused = false
        init(conn: NWConnection, role: Role) {
            self.conn = conn
            self.role = role
        }
    }

    private let queue: DispatchQueue
    private let identity: QuicIdentity
    private let options: Options
    /// Receives the files of the file channel. Nil: file streams are read to the end and dropped, as before stage 2.4.
    private let files: QuicFileInbox?
    weak var delegate: QuicListenerDelegate?
    /// The session shows the phone's screen: frames are read. Otherwise their streams are read to the end and dropped.
    var takesVideo = false

    private var listener: NWListener?
    private var announcedPort = false
    private var triedAnyPort = false
    private var peers: [Int: Peer] = [:]
    private var nextConnectionID = 1

    init(identity: QuicIdentity, options: Options = Options(), files: QuicFileInbox? = nil, queue: DispatchQueue) {
        self.identity = identity
        self.options = options
        self.files = files
        self.queue = queue
    }

    /// A file is being received (so the session is not idle, even while no byte moves: the last step can be a long copy to another disk).
    var hasActiveFileTransfers: Bool { files?.hasActive ?? false }

    // Every method below must be called on `queue`.

    func start() {
        stop()
        triedAnyPort = false
        startListener(port: options.preferredPort)
    }

    /// Stops accepting new connections. Connections already open stay until they are closed with `close`.
    func stop() {
        listener?.cancel()
        listener = nil
        announcedPort = false
    }

    func markAuthenticated(_ conn: Int) {
        guard let peer = peers[conn] else { return }
        peer.authenticated = true
        peer.sessionStream = peer.firstStream
        if options.datagrams { setUpDatagrams(peer) }
    }

    /// One line (the newline is added) on the authenticated connection's session stream.
    func writeSession(_ line: String) {
        guard let stream = peers.values.first(where: { $0.authenticated })?.sessionStream else { return }
        stream.send(content: Data((line + "\n").utf8), contentContext: .defaultMessage, isComplete: false,
                    completion: .contentProcessed { error in
            if error != nil { quicLog.error("session write failed") }
        })
    }

    /// Refuses the connection on its first stream: `NO\n` + FIN, or a cancel if that stream cannot be answered.
    func rejectInBand(_ conn: Int) {
        guard let peer = peers[conn], let stream = peer.firstStream else { return }
        if peer.firstStreamIsBidirectional {
            stream.send(content: Data("NO\n".utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        } else {
            stream.cancel()
        }
    }

    /// Frees our side of the connection after `afterMs` (the peer closes by itself once it has been told in-band).
    func close(_ conn: Int, afterMs: Int64) {
        guard let peer = peers[conn] else { return }
        if afterMs <= 0 {
            release(peer)
        } else {
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(afterMs))) { [weak self, weak peer] in
                if let self, let peer { self.release(peer) }
            }
        }
    }

    /// Frees our side of a connection: its streams and datagram flow first, then the group.
    private func release(_ peer: Peer) {
        abandonFiles(of: peer)
        for stream in peer.openStreams.values { stream.cancel() }
        peer.openStreams.removeAll()
        peer.datagramFlow?.cancel()
        peer.group.cancel()
    }

    // MARK: sending files (stage 2.5)

    /// A new bidirectional stream to the phone on the session's (authenticated) connection, or nil when there is none. The stream is cancelled
    /// together with the connection (`release`); a finished or cancelled one forgets itself.
    func openFileStream() -> QuicFileStreamIO? {
        guard let peer = peers.values.first(where: { $0.authenticated && !$0.gone }), let stream = NWConnection(from: peer.group) else { return nil }
        let key = ObjectIdentifier(stream)
        peer.openStreams[key] = stream
        stream.stateUpdateHandler = { [weak peer] state in
            switch state {
            case .failed, .cancelled: peer?.openStreams[key] = nil
            default: break
            }
        }
        stream.start(queue: queue)
        return NWFileStream(stream)
    }

    #if DEBUG
    // MARK: debug file push (stage 2.3)

    /// The bytes the test file consists of: `(offset * 31 + 7) % 251`, which repeats every 251 bytes, so one buffer serves every offset.
    private static let pushPattern: [UInt8] = (0..<(1_048_576 + 251)).map { UInt8(($0 * 31 + 7) % 251) }

    private final class PatternSource: QuicFileSource, @unchecked Sendable {
        let pattern: [UInt8]
        let size: Int64
        init(pattern: [UInt8], size: Int64) {
            self.pattern = pattern
            self.size = size
        }
        func read(offset: Int64, count: Int, done: @escaping @Sendable (Data?) -> Void) {
            let n = Int(min(Int64(count), size - offset))
            let start = Int(offset % 251)
            done(Data(pattern[start..<(start + n)]))
        }
    }

    /// DEBUG ONLY. The Mac starts a file stream toward the phone and sends a test file (`size` bytes of the pattern above), so the phone's
    /// receiver can be tried on a real device without a real file. It runs through the same sender as a real file (stage 2.5). `report` gets one
    /// line: `PUSHED ok <have> <ms>` (the phone said the file is in its final place) or `PUSHED err <code>` (the phone refused, or the stream
    /// broke: `write`).
    func pushTestFile(_ conn: Int, size: Int64, id: String, name: String, report: @escaping @Sendable (String) -> Void) {
        guard let io = openFileStream() else { return report("PUSHED err write") }
        let startedNs = DispatchTime.now().uptimeNanoseconds
        let header = QuicFileStream.Header(dir: nil, id: id, mime: "application/octet-stream", mtime: 1_700_000_000, name: name, size: size)
        let sender = QuicFileSender(
            io: io, source: PatternSource(pattern: Self.pushPattern, size: size), header: header, queue: queue,
            progress: { [weak self] _ in self?.delegate?.quicActivity() },   // a long transfer is activity: the session must not look idle
            completion: { outcome in
                switch outcome {
                case let .delivered(have): report("PUSHED ok \(have) \((DispatchTime.now().uptimeNanoseconds - startedNs) / 1_000_000)")
                case let .refused(code?): report("PUSHED err \(code.rawValue)")
                case .refused(nil), .cancelled, .broke, .sourceChanged: report("PUSHED err write")
                }
            }
        )
        sender.start()
    }

    #endif

    func sendDatagram(_ conn: Int, _ data: Data) {
        guard let flow = peers[conn]?.datagramFlow else { return }
        flow.send(content: data, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    /// Finished uni streams of this connection (the debug `COUNT` answer).
    func completedUniStreams(_ conn: Int) -> Int { peers[conn]?.completedUni ?? 0 }

    // MARK: listener

    private func makeParameters() -> NWParameters? {
        let quic = NWProtocolQUIC.Options(alpn: [QuicControl.alpn])
        let security = quic.securityProtocolOptions
        guard let secIdentity = sec_identity_create(identity.identity) else { return nil }
        sec_protocol_options_set_local_identity(security, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        quic.idleTimeout = 30_000
        quic.initialMaxData = 32 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalLocal = 8 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalRemote = 8 * 1024 * 1024
        quic.initialMaxStreamDataUnidirectional = 8 * 1024 * 1024
        quic.initialMaxStreamsBidirectional = options.initialMaxStreamsBidirectional
        quic.initialMaxStreamsUnidirectional = options.initialMaxStreamsUnidirectional
        if options.datagrams { quic.maxDatagramFrameSize = 1200 }
        return NWParameters(quic: quic)
    }

    private func startListener(port: UInt16) {
        let nwPort = port == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: port) ?? .any)
        guard let parameters = makeParameters(), let created = try? NWListener(using: parameters, on: nwPort) else {
            quicLog.error("listener could not be created")
            delegate?.quicListenerFailed()
            return
        }
        listener = created
        created.stateUpdateHandler = { [weak self, weak created] state in
            guard let self, let created, self.listener === created else { return }
            switch state {
            case .ready:
                guard !self.announcedPort, let bound = created.port?.rawValue else { return }
                self.announcedPort = true
                quicLog.info("listener ready")
                self.delegate?.quicListenerReady(port: Int(bound))
            case let .failed(error):
                if port != 0, !self.triedAnyPort, case .posix(.EADDRINUSE) = error {
                    quicLog.info("preferred port busy, using a free one")
                    self.triedAnyPort = true
                    created.cancel()
                    self.listener = nil
                    self.startListener(port: 0)
                } else {
                    quicLog.error("listener failed")
                    self.listener = nil
                    self.delegate?.quicListenerFailed()
                }
            default:
                break
            }
        }
        // ONLY the group handler: assigning `newConnectionHandler` as well makes the listener fail with EINVAL (stage 0.3 finding 1).
        created.newConnectionGroupHandler = { [weak self] group in self?.accept(group) }
        created.start(queue: queue)
    }

    // MARK: connections

    private func accept(_ group: NWConnectionGroup) {
        let id = nextConnectionID
        nextConnectionID += 1
        guard delegate?.quicConnectionArrived(id) == true else {
            quicLog.info("connection refused")
            group.cancel()
            return
        }
        let peer = Peer(id: id, group: group)
        peers[id] = peer
        group.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.gone(peer)   // `failed(EINVAL)` is how a closed connection looks (stage 0.3 finding 2)
            default: break
            }
        }
        group.newConnectionHandler = { [weak self] stream in self?.accept(stream, of: peer) }
        group.start(queue: queue)
    }

    private func gone(_ peer: Peer) {
        guard !peer.gone else { return }
        peer.gone = true
        peers[peer.id] = nil
        abandonFiles(of: peer)
        peer.datagramFlow?.cancel()
        delegate?.quicConnectionLost(peer.id)
    }

    // MARK: streams

    private func accept(_ stream: NWConnection, of peer: Peer) {
        // What this "connection" is, and so its role, is only known once it is `.ready` (its metadata is not readable before).
        let state = StreamState(conn: stream, role: .pending)
        peer.openStreams[ObjectIdentifier(stream)] = stream
        stream.stateUpdateHandler = { [weak self] connState in
            switch connState {
            case .ready:
                guard !state.started, !state.finished else { return }
                state.started = true
                self?.streamReady(state, of: peer)
            case .failed:
                self?.finish(state, of: peer)
            default:
                break
            }
        }
        stream.start(queue: queue)
    }

    private func streamReady(_ state: StreamState, of peer: Peer) {
        let meta = state.conn.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
        // A datagram that arrives while no datagram flow is attached surfaces here as a "connection" too, with stream identifier 0 like the
        // session stream (stage 1.6 finding): only its datagram frame size gives it away. It is never a stream, so it must neither become
        // the session candidate nor be answered (a refusal written to it would go back as a datagram).
        if (meta?.usableDatagramFrameSize ?? 0) > 0 {
            state.finished = true
            state.conn.cancel()
            return
        }
        // Client-initiated streams count 0,4,8… (bidi) and 2,6,10… (uni): bit 1 of the identifier is the direction.
        state.isBidirectional = meta.map { ($0.streamIdentifier & 0x2) == 0 } ?? true
        // The first stream of a connection is the session candidate; before authentication nothing else is served; after it every
        // other stream is a data stream.
        if peer.authenticated {
            state.role = .data
        } else if peer.firstStream == nil {
            state.role = .sessionCandidate
            peer.firstStream = state.conn
            peer.firstStreamIsBidirectional = state.isBidirectional
        } else {
            state.finished = true
            state.conn.cancel()
            return
        }
        receive(state, of: peer)
    }

    private func receive(_ state: StreamState, of peer: Peer) {
        state.conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !state.finished else { return }
            if let data, !data.isEmpty {
                state.buffer.append(data)
                if peer.authenticated { self.delegate?.quicActivity() }
            }
            let ended = isComplete || error != nil
            if ended { state.peerEnded = true }
            if error != nil { state.peerFailed = true }
            self.process(state, of: peer, ended: ended)
            if !ended, !state.finished, !state.paused { self.receive(state, of: peer) }
        }
    }

    private func process(_ state: StreamState, of peer: Peer, ended: Bool) {
        switch state.role {
        case .sessionCandidate:
            guard state.buffer.count >= 32 || ended else { return }
            let token = [UInt8](state.buffer.prefix(32))
            state.buffer.removeFirst(min(32, state.buffer.count))
            state.role = .refused   // until the session accepts it (markAuthenticated flips the peer, below)
            delegate?.quicSessionStream(peer.id, token: token, isBidirectional: state.isBidirectional)
            if peer.authenticated, peer.firstStream === state.conn {
                state.role = .session
                drainLines(state, of: peer)
            } else {
                state.finished = true   // refused: the in-band `NO` was written by the delegate's effect; stop reading this stream
            }
        case .session:
            drainLines(state, of: peer)
            if ended { state.finished = true }
        case .data:
            drainData(state, of: peer, ended: ended)
        case .file:
            _ = driveFile(state, of: peer)
        case .video:
            driveVideo(state, of: peer, ended: ended)
        case .pending, .refused:
            state.finished = true
        }
    }

    private func drainLines(_ state: StreamState, of peer: Peer) {
        while let newline = state.buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: state.buffer[..<newline], as: UTF8.self)
            state.buffer.removeSubrange(...newline)
            delegate?.quicSessionLine(peer.id, line)
        }
    }

    private func drainData(_ state: StreamState, of peer: Peer, ended: Bool) {
        if !state.channelKnown, !state.buffer.isEmpty {
            switch QuicChannel.parse([UInt8](state.buffer.prefix(8))) {
            case .needMoreBytes:
                if !ended { return }
                finish(state, of: peer)
                return
            case .unknown:
                quicLog.info("stream with an unknown channel cancelled")
                finish(state, of: peer)
                return
            case let .channel(channel, consumed):
                state.channelKnown = true
                if channel == .file, state.isBidirectional, files != nil {
                    // The file decoder reads the channel varint itself, so nothing is consumed here.
                    state.role = .file
                    peer.fileStates[ObjectIdentifier(state.conn)] = state
                    _ = driveFile(state, of: peer)
                    return
                }
                if channel == .screen, !state.isBidirectional, takesVideo {
                    state.role = .video   // `VideoStream.decode` reads the channel itself
                    driveVideo(state, of: peer, ended: ended)
                    return
                }
                state.buffer.removeFirst(consumed)
            }
        }
        // Nobody takes this channel now (the camera comes with phase 5): the body is read to the end and dropped.
        state.buffer.removeAll(keepingCapacity: true)
        if ended { finish(state, of: peer) }
    }

    /// One frame: its header, then `length` bytes. It is handed on with its last byte, without waiting for the end of the stream. A stream that ends
    /// before that was taken back by the phone (stage 3.4) or broke; the gap in the numbers says so.
    private func driveVideo(_ state: StreamState, of peer: Peer, ended: Bool) {
        if state.videoHeader == nil {
            switch VideoStream.decode([UInt8](state.buffer.prefix(32))) {
            case .needMore:
                if ended { finish(state, of: peer) }
                return
            case .invalid:
                quicLog.info("a frame with an unusable header was dropped")
                finish(state, of: peer)
                return
            case let .header(header, consumed):
                state.videoHeader = header
                state.buffer.removeFirst(consumed)
            }
        }
        if let header = state.videoHeader, !state.videoDelivered, state.buffer.count >= header.length {
            state.videoDelivered = true
            let data = Data(state.buffer.prefix(header.length))
            delegate?.quicVideoFrame(VideoFrame(number: header.number, ptsUs: header.ptsUs, picture: header.picture, data: data))
        }
        if state.videoDelivered { state.buffer = Data() }
        if ended { finish(state, of: peer) }
    }

    /// A data stream is done: release it and keep the peer's stream credit ahead of what it opens.
    private func finish(_ state: StreamState, of peer: Peer) {
        guard !state.finished else { return }
        state.finished = true
        peer.openStreams[ObjectIdentifier(state.conn)] = nil
        peer.fileStates[ObjectIdentifier(state.conn)] = nil
        abandonFile(state)
        state.conn.cancel()   // without this Network.framework keeps every finished stream alive (stage 0.5 finding 15)
        guard state.role == .data || state.role == .file || state.role == .video else { return }   // the session stream and refused streams spend no credit that must be renewed
        let completed: Int
        if state.isBidirectional {
            peer.completedBi += 1
            completed = peer.completedBi
        } else {
            peer.completedUni += 1
            completed = peer.completedUni
        }
        guard options.raiseStreamCredit, StreamCredit.raiseDue(completed: completed),
              let meta = peer.group.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata else { return }
        if state.isBidirectional {
            meta.localMaxStreamsBidirectional = StreamCredit.limit(completed: completed, headroom: options.initialMaxStreamsBidirectional)
        } else {
            meta.localMaxStreamsUnidirectional = StreamCredit.limit(completed: completed, headroom: options.initialMaxStreamsUnidirectional)
        }
    }

    // MARK: files (stage 2.4)

    /// One megabyte is written at a time: smaller pieces would spend the time on system calls (the phone batches the same way).
    private static let fileBatch = 1_048_576
    /// The result and the FIN are written, then the stream is cancelled after this delay rather than at once: a `cancel()` right behind a
    /// `send` may abort data Network.framework has not delivered yet (the same caution as `close(_:afterMs:)`). A precaution, not a measurement.
    private static let fileCloseDelay: DispatchTimeInterval = .milliseconds(1500)

    private enum FileStep { case needInput, waiting }

    /// Runs the file state machine as far as the bytes in `state.buffer` allow. `.needInput`: nothing more can happen until bytes arrive.
    /// `.waiting`: an asynchronous step is running (or the stream is finished) and will call back.
    private func driveFile(_ state: StreamState, of peer: Peer) -> FileStep {
        guard let files else {
            finish(state, of: peer)
            return .waiting
        }
        if state.peerFailed {
            finish(state, of: peer)   // abandons the transfer: the slot is freed, the `.qpart` stays
            return .waiting
        }
        while true {
            switch state.filePhase {
            case .header:
                guard !state.buffer.isEmpty else {
                    if state.peerEnded { finish(state, of: peer); return .waiting }
                    return .needInput
                }
                let bytes = [UInt8](state.buffer)
                state.buffer.removeAll(keepingCapacity: true)
                state.fedBytes += bytes.count
                switch state.fileDecoder.feed(bytes) {
                case .needMore:
                    if state.peerEnded { finish(state, of: peer); return .waiting }
                    return .needInput
                case .invalid(.notFile):
                    finish(state, of: peer)
                    return .waiting
                case .invalid(.badHeader):
                    replyFile(state, of: peer, QuicFileStream.encodeResult(ok: false, err: .badHeader))
                    return .waiting
                case .invalid(.badId):
                    replyFile(state, of: peer, QuicFileStream.encodeResult(ok: false, err: .badId))
                    return .waiting
                case let .header(header, consumed):
                    // What follows the header in the bytes already read is the start of the body.
                    state.buffer = Data(bytes.suffix(state.fedBytes - consumed))
                    state.filePhase = .offering
                    state.fileHeader = header
                    state.paused = true
                    files.offer(header) { [weak self] result in
                        self?.queue.async { self?.fileOffered(state, of: peer, result) }
                    }
                    return .waiting
                }
            case .offering, .finishing, .done:
                return .waiting
            case .body:
                guard let ticket = state.fileTicket else {
                    finish(state, of: peer)
                    return .waiting
                }
                if !state.buffer.isEmpty, state.buffer.count >= Self.fileBatch || state.peerEnded {
                    let chunk = state.buffer
                    let count = Int64(chunk.count)
                    state.buffer = Data()
                    state.paused = true
                    files.write(ticket, chunk) { [weak self] result in
                        self?.queue.async { self?.fileWritten(state, of: peer, count, result) }
                    }
                    return .waiting
                }
                if state.peerEnded {
                    state.filePhase = .finishing
                    state.paused = true
                    reportFile(state, force: true)
                    files.finish(ticket) { [weak self] result in
                        self?.queue.async { self?.fileFinished(state, of: peer, result) }
                    }
                    return .waiting
                }
                return .needInput
            }
        }
    }

    /// After an asynchronous step: go on with the bytes at hand, or ask for more.
    private func resumeFile(_ state: StreamState, of peer: Peer) {
        state.paused = false
        guard !state.finished else { return }
        if driveFile(state, of: peer) == .needInput, !state.paused, !state.finished { receive(state, of: peer) }
    }

    private func fileOffered(_ state: StreamState, of peer: Peer, _ result: QuicFileInbox.OfferResult) {
        state.paused = false
        switch result {
        case let .refused(code):
            guard !state.finished else { return }
            replyFile(state, of: peer, QuicFileStream.encodeResult(ok: false, err: code))
        case let .accepted(have, ticket):
            guard !state.finished else {
                files?.abandon(ticket)   // the stream went away while the inbox was deciding
                return
            }
            state.fileTicket = ticket
            if state.fileCancelled { return refuseCancelled(state, of: peer) }
            state.filePhase = .body
            state.fileKey = ticket.serial
            state.fileDone = have
            reportFile(state, force: true)
            state.conn.send(content: Data(QuicFileStream.encodeHave(have)), contentContext: .defaultMessage, isComplete: false,
                            completion: .contentProcessed { _ in })
            resumeFile(state, of: peer)
        }
    }

    private func fileWritten(_ state: StreamState, of peer: Peer, _ count: Int64, _ result: QuicFileInbox.WriteResult) {
        guard state.filePhase == .body else { return }   // cancelled while this block was written: the answer is out already
        state.paused = false
        guard !state.finished else { return }
        switch result {
        case .ok:
            state.fileDone += count
            reportFile(state, force: false)
            resumeFile(state, of: peer)
        case .overflow: replyFile(state, of: peer, QuicFileStream.encodeResult(ok: false, err: .size))
        case .failed: replyFile(state, of: peer, QuicFileStream.encodeResult(ok: false, err: .write))
        }
    }

    private func fileFinished(_ state: StreamState, of peer: Peer, _ result: QuicFileInbox.FinishResult) {
        state.paused = false
        // The app hears about the file even if the stream is gone by now: it is on disk and the user should be told.
        switch result {
        case let .saved(url): delegate?.quicFileSaved(url)
        case let .failed(code): if code == .write { delegate?.quicFileFailed() }
        }
        guard !state.finished else { return }
        switch result {
        case .saved: replyFile(state, of: peer, QuicFileStream.encodeResult(ok: true))
        case let .failed(code): replyFile(state, of: peer, QuicFileStream.encodeResult(ok: false, err: code))
        }
    }

    /// Writes the answer, then the FIN as an empty final message of its own (stage 0.6: a final message that carries data left its tail
    /// undelivered), and ends the stream a moment later.
    private func replyFile(_ state: StreamState, of peer: Peer, _ message: [UInt8]) {
        state.filePhase = .done
        state.paused = true
        endFileReport(state)
        state.conn.send(content: Data(message), contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { _ in })
        state.conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        queue.asyncAfter(deadline: .now() + Self.fileCloseDelay) { [weak self] in self?.finish(state, of: peer) }
    }

    /// The stream is over without an answer (it failed, or the connection went): free the inbox slot and keep the `.qpart` for a resume.
    private func abandonFile(_ state: StreamState) {
        guard state.role == .file, state.filePhase != .done, let ticket = state.fileTicket else { return }
        state.fileTicket = nil
        files?.abandon(ticket)
        endFileReport(state)   // after the abandon: whoever looks at the partials now finds this one
    }

    /// The user does not want what is arriving (stage 2.9): every file still coming in is refused with `cancelled`, its `.qpart` stays for a
    /// resume. A file whose last byte is here is not stopped: it is being moved into place and the phone hears `ok`.
    func cancelReceives() {
        for peer in peers.values {
            for state in peer.fileStates.values where !state.finished {
                switch state.filePhase {
                case .offering: state.fileCancelled = true
                case .body: refuseCancelled(state, of: peer)
                case .header, .finishing, .done: break
                }
            }
        }
    }

    /// The answer goes first and the stream is dropped a moment later (`replyFile`): a stopped stream alone looks like a lost connection to
    /// the phone, which would send the file again by itself.
    private func refuseCancelled(_ state: StreamState, of peer: Peer) {
        abandonFile(state)
        replyFile(state, of: peer, QuicFileStream.encodeResult(ok: false, err: .cancelled))
    }

    private static let fileReportEveryNs: UInt64 = 250_000_000

    private func reportFile(_ state: StreamState, force: Bool) {
        guard let key = state.fileKey, let header = state.fileHeader else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard force || now - state.fileReportedNs >= Self.fileReportEveryNs else { return }
        state.fileReportedNs = now
        delegate?.quicFileProgress(QuicFileProgress(key: key, name: header.name, done: state.fileDone, size: header.size))
    }

    private func endFileReport(_ state: StreamState) {
        guard let key = state.fileKey else { return }
        state.fileKey = nil
        delegate?.quicFileEnded(key)
    }

    private func abandonFiles(of peer: Peer) {
        for state in peer.fileStates.values {
            abandonFile(state)
            state.finished = true
        }
        peer.fileStates.removeAll()
    }

    // MARK: datagrams

    private func setUpDatagrams(_ peer: Peer) {
        guard peer.datagramFlow == nil else { return }
        let datagram = NWProtocolQUIC.Options(alpn: [QuicControl.alpn])
        datagram.isDatagram = true
        datagram.maxDatagramFrameSize = 1200
        guard let flow = peer.group.extract(connectionTo: nil, using: datagram) else {
            quicLog.error("datagram flow unavailable")
            return
        }
        peer.datagramFlow = flow
        flow.start(queue: queue)
        receiveDatagrams(flow, of: peer)
    }

    private func receiveDatagrams(_ flow: NWConnection, of peer: Peer) {
        flow.receiveMessage { [weak self] data, _, _, error in
            guard let self, !peer.gone, error == nil else { return }   // a closed connection ends the flow with ENOTCONN: stop quietly
            if let data, !data.isEmpty, peer.authenticated {
                self.delegate?.quicActivity()
                self.delegate?.quicDatagram(peer.id, data)
            }
            if data != nil { self.receiveDatagrams(flow, of: peer) }
        }
    }
}

// MARK: - the driver

/// Joins the pure rules (`QuicSession`) to the listener: feeds events in, carries the effects out, and keeps the clock.
/// All of it runs on one serial queue; the public entry points hop onto it.
final class QuicServer: QuicListenerDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let session: QuicSession
    private let listener: QuicListener
    private let send: @Sendable (QuicAction) -> Void
    private let now: @Sendable () -> Int64
    private var timer: DispatchSourceTimer?
    private var lastReported: QuicSession.State = .idle

    /// Callers of `ensureSession` still waiting for a session (stage 2.5); touched only on `queue`.
    private var sessionWaiters: [Int: @Sendable (Bool) -> Void] = [:]
    private var nextWaiter = 0
    /// The files this Mac is sending right now (stage 2.5): a transfer is activity even while no byte moves, and the rate applies to all of them.
    private var activeSenders: [UUID: QuicFileSender] = [:]
    private var fileRate: Double = 0

    /// Told (on this server's queue) after every change of the session's state, once per change. The debug test session uses it.
    var onStateChange: (@Sendable (QuicSession.State) -> Void)?
    /// The same, only for a session that shows the phone's screen (stage 3.2).
    var onCastState: (@Sendable (QuicSession.State) -> Void)?

    /// Told (on this server's queue) when a file received over QUIC is in its final place, and when one could not be written (stage 2.4).
    var onFileSaved: (@Sendable (URL) -> Void)?
    var onFileFailed: (@Sendable () -> Void)?
    /// The same for the progress of files coming in, and the end of each one that was reported (stage 2.9).
    var onFileProgress: (@Sendable (QuicFileProgress) -> Void)?
    var onFileEnded: (@Sendable (UInt64) -> Void)?

    /// The phone's screen, frame by frame and in order (stage 3.4); on this server's queue. Stage 3.6 shows it.
    var onVideoFrame: (@Sendable (VideoFrame) -> Void)?
    /// What the phone says about the picture (stage 3.7). In order with `onCastState`: a reason comes before the end it explains.
    var onCastSaid: (@Sendable (CastState) -> Void)?
    private var video = VideoReceiver()
    private var videoTimer: DispatchSourceTimer?

    /// `send` delivers a `q.*` action to the phone (it is called on this server's queue).
    init(identity: QuicIdentity,
         config: QuicSession.Config,
         options: QuicListener.Options = QuicListener.Options(),
         files: QuicFileInbox? = nil,
         queue: DispatchQueue = DispatchQueue(label: "dev.grkn.LinkToMac.quic"),
         now: @escaping @Sendable () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) },
         makeToken: @escaping () -> [UInt8]? = QuicServer.randomToken,
         send: @escaping @Sendable (QuicAction) -> Void) {
        self.queue = queue
        self.now = now
        self.send = send
        session = QuicSession(config: config, fingerprint: identity.fingerprint, makeToken: makeToken)
        var effective = options
        effective.datagrams = effective.datagrams || config.supportedKinds.contains(.echo)
        listener = QuicListener(identity: identity, options: effective, files: files, queue: queue)
        listener.delegate = self
        #if DEBUG
        // Also the marker `scripts/quic-it.sh --release` looks for: this sentence exists in a Debug binary only.
        if config.supportedKinds.contains(.echo) { quicLog.info("debug echo kind is enabled") }
        #endif
    }

    static func randomToken() -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 32)
        return SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess ? bytes : nil
    }

    /// An action from the phone. `onLan`: the phone is connected over the LAN.
    func receive(_ action: QuicAction, onLan: Bool) {
        queue.async { [self] in perform(session.receive(action, onLan: onLan, nowMs: now())) }
    }

    /// The Mac asks the phone for a session (the phone answers with `q.accept`, which arrives through `receive`). Nothing happens when it
    /// cannot be made: another session is active, the phone is not on the LAN, or the kind is not served (`QuicSession.request`).
    func request(_ kind: QuicKind, onLan: Bool) {
        queue.async { [self] in
            perform(session.request(kind, sid: UUID().uuidString.lowercased(), onLan: onLan, nowMs: now()))
        }
    }

    /// What became of `requestCast`.
    enum CastAnswer: Equatable, Sendable { case asked, refused(QuicRejectReason), occupied }

    /// The Mac asks to see the phone's screen (stage 3.2). An idle file session makes room, a running transfer is left alone.
    func requestCast(_ wish: VideoWish, onLan: Bool, answer: @escaping @Sendable (CastAnswer) -> Void) {
        queue.async { [self] in
            switch session.ask(.cast, sid: UUID().uuidString.lowercased(), video: wish, transferring: listener.hasActiveFileTransfers || !activeSenders.isEmpty,
                               onLan: onLan, nowMs: now()) {
            case let .asked(effects):
                answer(.asked)
                perform(effects)
            case let .refused(reason): answer(.refused(reason))
            case .occupied: answer(.occupied)
            }
        }
    }

    /// The Mac stops asking for the phone's screen, or stops looking at it. Another kind of session is not touched.
    func endCast() {
        queue.async { [self] in
            if session.kind == .cast { perform(session.end(.localEnded, nowMs: now())) }
        }
    }

    /// The Mac ends the session (the user, Unpair, the phone's link going away).
    func end() {
        queue.async { [self] in perform(session.end(.localEnded, nowMs: now())) }
    }

    /// The LAN-direct link to the phone went away: the session ends and the listener closes.
    func linkLost() {
        queue.async { [self] in perform(session.linkLost(nowMs: now())) }
    }

    /// Makes sure a session is open (stage 2.5): asks the phone for a `file` session when there is none, and answers `true` once it is open or
    /// `false` when it cannot be made (the phone is not on the LAN, another kind of session is active, the phone refused or did not answer)
    /// or `timeoutMs` passes. Several callers share one request. Never ends a session by itself.
    func ensureSession(onLan: Bool, timeoutMs: Int64, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            if session.state == .connected { return completion(true) }
            let id = nextWaiter
            nextWaiter += 1
            sessionWaiters[id] = completion
            switch session.state {
            case .requested, .accepted, .offered: break   // already on its way: wait for it
            case .idle, .ended, .connected:
                perform(session.request(.file, sid: UUID().uuidString.lowercased(), onLan: onLan, nowMs: now()))
                switch session.state {
                case .requested, .accepted, .offered, .connected: break
                case .idle, .ended: resolveWaiters(false)   // refused at once: nothing is on its way
                }
            }
            if sessionWaiters[id] != nil {
                queue.asyncAfter(deadline: .now() + .milliseconds(Int(timeoutMs))) { [self] in
                    sessionWaiters.removeValue(forKey: id)?(false)
                }
            }
        }
    }

    private func resolveWaiters(_ result: Bool) {
        let waiting = sessionWaiters
        sessionWaiters.removeAll()
        for completion in waiting.values { completion(result) }
    }

    /// Starts sending one file over the open session (stage 2.5) and returns the sender (to cancel it), or nil when there is no open session.
    /// `progress` and `completion` run on this server's queue. Call from any thread but this server's queue.
    func startFileSend(header: QuicFileStream.Header, source: QuicFileSource,
                       progress: @escaping @Sendable (Int64) -> Void,
                       completion: @escaping @Sendable (QuicFileSender.Outcome) -> Void) -> QuicFileSender? {
        queue.sync { [self] in
            guard session.state == .connected, let io = listener.openFileStream() else { return nil }
            let key = UUID()
            let sender = QuicFileSender(
                io: io, source: source, header: header, queue: queue,
                progress: { [weak self] done in
                    self?.session.touch(nowMs: self?.now() ?? 0)   // moving bytes is activity: the session must not look idle
                    progress(done)
                },
                completion: { [weak self] outcome in
                    self?.activeSenders.removeValue(forKey: key)
                    completion(outcome)
                }
            )
            activeSenders[key] = sender
            if fileRate > 0 { sender.setRate(fileRate) }
            sender.start()
            return sender
        }
    }

    /// Stops every file still coming in (stage 2.9); the phone hears `cancelled` and does not send it again by itself.
    func cancelReceive() {
        queue.async { [self] in listener.cancelReceives() }
    }

    /// Bytes per second for every file being sent and for the next ones; 0 = unlimited. Faz 6.1's delay controller drives this.
    func setFileRate(_ bytesPerSecond: Double) {
        queue.async { [self] in
            fileRate = max(0, bytesPerSecond)
            for sender in activeSenders.values { sender.setRate(fileRate) }
        }
    }

    func state(_ completion: @escaping @Sendable (QuicSession.State) -> Void) {
        queue.async { [self] in completion(session.state) }
    }

    // MARK: effects

    private func perform(_ effects: [QuicEffect]) {
        for effect in effects {
            switch effect {
            case let .sendAction(action): send(action)
            case .openListener: listener.start()
            case .closeListener: listener.stop()
            case let .writeSession(line): listener.writeSession(line)
            case let .rejectInBand(conn): listener.rejectInBand(conn)
            case let .closeConnection(conn, grace): listener.close(conn, afterMs: grace)
            }
        }
        reschedule()
        let current = session.state
        if !sessionWaiters.isEmpty {
            switch current {
            case .connected: resolveWaiters(true)
            case .ended: resolveWaiters(false)
            default: break
            }
        }
        if current != lastReported {
            lastReported = current
            onStateChange?(current)
            if session.kind == .cast { onCastState?(current) }
            listener.takesVideo = current == .connected && session.kind == .cast
            video = VideoReceiver()
            scheduleVideo()
        }
    }

    private func reschedule() {
        timer?.cancel()
        timer = nil
        guard let deadline = session.nextDeadlineMs else { return }
        let delay = max(0, deadline - now())
        let fresh = DispatchSource.makeTimerSource(queue: queue)
        fresh.schedule(deadline: .now() + .milliseconds(Int(delay)))
        fresh.setEventHandler { [weak self] in
            guard let self else { return }
            // A file being received counts as activity even while no byte moves (the last step can be a long copy to another disk).
            if listener.hasActiveFileTransfers || !activeSenders.isEmpty { session.touch(nowMs: now()) }
            perform(session.tick(nowMs: now()))
        }
        fresh.resume()
        timer = fresh
    }

    // MARK: QuicListenerDelegate

    func quicListenerReady(port: Int) {
        var announced = port
        #if DEBUG
        // `examples/narrow_link.rs` stands between the phone and this listener (stage 3.5): the phone is told its port.
        if let other = ProcessInfo.processInfo.environment["LTM_QUIC_OFFER_PORT"].flatMap(Int.init) { announced = other }
        #endif
        perform(session.listenerReady(port: announced, nowMs: now()))
    }

    func quicListenerFailed() { perform(session.listenerFailed(nowMs: now())) }

    func quicConnectionArrived(_ conn: Int) -> Bool {
        let accepted = session.connectionArrived(conn, nowMs: now())
        reschedule()
        return accepted
    }

    func quicSessionStream(_ conn: Int, token: [UInt8], isBidirectional: Bool) {
        let effects = session.sessionStreamOpened(conn, token: token, isBidirectional: isBidirectional, nowMs: now())
        // The peer must be marked before `OK` is written: `writeSession` goes to the authenticated connection.
        if session.state == .connected { listener.markAuthenticated(conn) }
        perform(effects)
    }

    func quicConnectionLost(_ conn: Int) { perform(session.connectionLost(conn, nowMs: now())) }

    func quicActivity() { session.touch(nowMs: now()) }

    func quicSessionLine(_ conn: Int, _ line: String) {
        session.touch(nowMs: now())
        if session.kind == .cast {
            if let said = CastState(line: line) { onCastSaid?(said) }   // anything else is from a newer phone
            return
        }
        #if DEBUG
        // The debug `echo` kind: every line comes back; `COUNT` reports how many uni streams the Mac has read to the end.
        if session.config.supportedKinds.contains(.echo) {
            // `PUSH <size> <id> <name>`: the phone asks for a test file (stage 2.3, `mobile/scripts/quic-device-test.sh file`).
            let push = line.split(separator: " ", maxSplits: 3).map(String.init)
            if push.count == 4, push[0] == "PUSH", let size = Int64(push[1]) {
                listener.pushTestFile(conn, size: size, id: push[2], name: push[3]) { [weak self] report in
                    self?.queue.async { self?.listener.writeSession(report) }
                }
                return
            }
            listener.writeSession(line == "COUNT" ? "COUNT \(listener.completedUniStreams(conn))" : line)
        }
        #endif
    }

    func quicFileSaved(_ url: URL) { onFileSaved?(url) }

    func quicFileFailed() { onFileFailed?() }

    func quicFileProgress(_ progress: QuicFileProgress) { onFileProgress?(progress) }

    func quicFileEnded(_ key: UInt64) { onFileEnded?(key) }

    // MARK: the phone's screen (stage 3.4)

    func quicVideoFrame(_ frame: VideoFrame) { carryOut(video.arrived(frame, nowMs: now())) }

    /// Whoever shows the picture has just begun to look, or cannot go on without a whole frame.
    func askForKeyFrame() {
        queue.async { [self] in carryOut([.askForKey]) }
    }

    /// The user chose another picture while this one is shown (stage 3.5). Without a picture it goes nowhere: the next request says it.
    func changeCast(_ wish: VideoWish) {
        queue.async { [self] in if listener.takesVideo { listener.writeSession(wish.line) } }
    }

    /// For the measurements (stage 3.4): frames that arrived, that came too late, and key frames asked for.
    func videoCounts(_ completion: @escaping @Sendable (_ arrived: Int, _ late: Int, _ asked: Int) -> Void) {
        queue.async { [self] in completion(video.arrived, video.late, video.asked) }
    }

    private func carryOut(_ outputs: [VideoReceiver.Output]) {
        for output in outputs {
            switch output {
            case let .show(frame): onVideoFrame?(frame)
            case .askForKey: if listener.takesVideo { listener.writeSession(VideoStream.keyRequest) }
            }
        }
        scheduleVideo()
    }

    private func scheduleVideo() {
        guard let deadline = video.nextDeadlineMs else {
            videoTimer?.cancel()
            videoTimer = nil
            return
        }
        // Frames come sixty times a second and most leave the deadline alone: one timer, set again when it fires too early.
        guard videoTimer == nil else { return }
        let fresh = DispatchSource.makeTimerSource(queue: queue)
        fresh.schedule(deadline: .now() + .milliseconds(Int(max(0, deadline - now()))))
        fresh.setEventHandler { [weak self] in
            guard let self else { return }
            videoTimer?.cancel()
            videoTimer = nil
            carryOut(video.tick(nowMs: now()))
        }
        fresh.resume()
        videoTimer = fresh
    }

    func quicDatagram(_ conn: Int, _ data: Data) {
        session.touch(nowMs: now())
        #if DEBUG
        if session.config.supportedKinds.contains(.echo) { listener.sendDatagram(conn, data) }
        #endif
    }
}

/// A real stream toward the phone as the file sender uses it (stage 2.5): sends with the FIN as its own empty final message, one framed
/// message per read. Created by `QuicListener.openFileStream`.
private final class NWFileStream: QuicFileStreamIO, @unchecked Sendable {
    private let stream: NWConnection

    init(_ stream: NWConnection) { self.stream = stream }

    func send(_ data: Data?, final: Bool, completion: @escaping @Sendable (Bool) -> Void) {
        stream.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: final,
                    completion: .contentProcessed { error in completion(error == nil) })
    }

    func receiveMessage(_ done: @escaping @Sendable ([UInt8]?) -> Void) { read(Data(), done) }

    /// With an application error set the stream is RESET. A plain `cancel()` ends it with a FIN, which tells the phone "that was the whole file":
    /// it answered `size` and showed "Couldn't save file" for a send the user had cancelled (stage 2.9, found on a device).
    func cancel() {
        (stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata)?.streamApplicationErrorCode = 1
        stream.cancel()
    }

    private func read(_ buffer: Data, _ done: @escaping @Sendable ([UInt8]?) -> Void) {
        stream.receive(minimumIncompleteLength: 1, maximumLength: QuicFileStream.headerMaxBytes + 2) { [weak self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let length = QuicFileStream.messageLength(prefix: [UInt8](buffer.prefix(2))), buffer.count >= length {
                return done([UInt8](buffer.prefix(length)))
            }
            if isComplete || error != nil { return done(nil) }
            self?.read(buffer, done)
        }
    }
}
