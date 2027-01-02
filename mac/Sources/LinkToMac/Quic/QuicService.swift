import Foundation
import Observation

/// The app's end of the QUIC session protocol (plan stage 1.6): turns a phone's `q.*` action into the server's work and the server's
/// answers back into `cmd` frames. Everything with rules lives in `QuicSession`, everything with sockets in `QuicListener`; this is
/// only the wiring to `RelayClient`, which is why it is the one QUIC file the unit tests do not compile.
///
/// The server (and with it the Keychain identity) is created on the first request, not at launch: an app that is never asked for a
/// session never opens a port or touches the Keychain.
@MainActor
@Observable
final class QuicService {
    @ObservationIgnored private weak var client: RelayClient?
    @ObservationIgnored private var server: QuicServer?
    /// Receives the files of the QUIC file channel (stage 2.4). One for the app's lifetime: it owns the `.qpart` folder, which survives
    /// a new pairing (an unpaired phone simply never offers those ids again, and the launch scan removes them after six hours).
    @ObservationIgnored private let files = QuicFileInbox(destination: { FileDropStore.currentFolder() })

    #if DEBUG
    /// What the debug "QUIC test session" (Settings ▸ General, debug builds only) shows.
    private(set) var testStatus = "Not run"
    @ObservationIgnored private var reachedConnected = false
    #endif

    /// Kinds this Mac serves: `file` in every build (stage 2.5); the debug `echo` in debug builds; screen and camera add theirs later.
    private static var supportedKinds: Set<QuicKind> {
        #if DEBUG
        return [.file, .echo]
        #else
        return [.file]
        #endif
    }

    /// The phone's screen on this Mac (stage 3.2).
    @ObservationIgnored let cast = CastController()
    /// The server for the picture's queue, which is not the main one.
    @ObservationIgnored private let serverBox = ServerBox()
    private final class ServerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var held: QuicServer?
        var server: QuicServer? {
            get { lock.withLock { held } }
            set { lock.withLock { held = newValue } }
        }
    }

    #if DEBUG
    @ObservationIgnored private let videoMeter = VideoMeter { NSLog("[CastTest] %@", $0) }
    @ObservationIgnored private let decodeMeter = VideoDecodeMeter { NSLog("[CastTest] %@", $0) }

    /// `linktomac://cast-key`, `cast-mark`, `cast-stats` and `cast-record?seconds=10` (`quic-device-test.sh castvideo`). The record is for the test
    /// pattern: it writes what the phone shows to a file.
    func castTest(_ what: String, seconds: Double) {
        switch what {
        case "cast-key":
            videoMeter.keyAsked()
            server?.askForKeyFrame()
        case "cast-mark": videoMeter.restart()
        case "cast-wish": cast.testWish.map { server?.changeCast($0) }
        case "cast-stats": server?.videoCounts { [videoMeter] _, late, asked in videoMeter.report(late: late, asked: asked) }
        case "cast-decode": decodeMeter.measure(seconds > 0)   // `?seconds=0` stops it
        case "cast-decode-stats":
            decodeMeter.report()
            cast.window.picture.counts { shown, failures in NSLog("[CastTest] PICTURE shown=%d failures=%d", shown, failures) }
        case "cast-pace": cast.window.picture.pace(seconds > 0)   // `?seconds=0` shows every frame as it comes
        case "cast-pace-stats": cast.window.picture.paceReport { NSLog("[CastTest] %@", $0) }
        case "cast-latency":   // `?seconds=` is the wall clock minus the phone's monotonic one, as this Mac's wall clock has it
            let uptime = Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime
            cast.window.picture.latency(ahead: seconds - uptime) { NSLog("[CastTest] %@", $0) }
        case "cast-break": cast.window.picture.breakDecoder()
        case "cast-record": videoMeter.record(seconds: seconds, to: URL(fileURLWithPath: "/tmp/linktomac-cast-record.h264"))
        default: break
        }
    }
    #endif

    init(client: RelayClient) {
        self.client = client
        client.cast = cast
        cast.onStart = { [weak self] in self?.startCast() }
        cast.onStop = { [weak self] in self?.server?.endCast() }
        cast.phoneName = { [weak client] in client?.phoneName }
        cast.window.onClose = { [weak self] in self?.cast.onStop?() }
        cast.window.onCopy = { [weak client] png in client?.copyPhoneScreen(png) }
        cast.window.picture.onNeedsKey = { [serverBox] in serverBox.server?.askForKeyFrame() }
        cast.settings.onChange = { [weak self] in
            guard let self else { return }
            server?.changeCast(cast.settings.wish)
        }
        // A QUIC session needs the LAN-direct link: when it goes away the session ends and the listener closes (stage 1.8).
        client.onLanPeerLost = { [weak self] in self?.server?.linkLost() }
        // One file can continue on the other path (stage 2.7): the two receivers hand a half-received file to each other.
        client.connectQuicInbox(files)
        // At launch the inbox folder is scanned (stage 2.6): partials older than six hours are deleted, the others stay for a resume.
        files.scan { [weak client] result in
            if result.removed > 0 { NSLog("[LinkToMac] quic inbox: expired partial files removed") }   // a fixed sentence: no count, no name
            Task { @MainActor in client?.refreshPartialsSoon() }   // what is left is listed as "Incomplete" (stage 2.9)
        }
        client.onCancelIncoming = { [weak self] in self?.server?.cancelReceive() }
        // Files this Mac sends to the phone go through QUIC when the rule says so (stage 2.5): the blocking send runs on the file sender's queue.
        client.quicFileRoute = { [weak self] item, id, mime, progress, isCancelled in
            let endpoint = DispatchQueue.main.sync { MainActor.assumeIsolated { self?.fileEndpoint() } }
            guard let endpoint else { return .unavailable }
            return QuicFileRoute.send(server: endpoint.server, onLan: endpoint.onLan, item: item, id: id, mime: mime, progress: progress, isCancelled: isCancelled)
        }
    }

    /// What a file send needs: the server (made on first use) and whether the phone is on the LAN right now. Nil when there is no identity.
    private func fileEndpoint() -> (server: QuicServer, onLan: Bool)? {
        guard let client, let server = ensureServer() else { return nil }
        return (server, client.lanIsActive)
    }

    /// A parsed `q.*` action from the phone (`RelayClient.onQuicControl`).
    func handle(_ action: QuicAction) {
        guard let client else { return }
        guard let server = ensureServer() else {
            // No identity, no session: say so instead of leaving the phone waiting for an offer.
            if case let .request(sid, _, _) = action { client.sendCommand(QuicControl.encode(.reject(sid: sid, reason: .busy))) }
            return
        }
        // A `q.end` is judged by the link the phone is really on: its dead LAN socket still counts as connected for a while (stage 3.2).
        if case .end = action { return server.receive(action, onLan: client.lanIsActive) }
        server.receive(action, onLan: client.lanPeerConnected)
    }

    /// The Cast button: asks the phone, or says at once why it cannot.
    private func startCast() {
        guard let client else { return }
        // No `q1` while the phone is right here: an app from before QUIC. On the relay it may just not have said so.
        guard client.lanIsActive else { return cast.notStarted(.notReachable) }
        guard client.peerCaps.caps.contains(QuicCaps.q1) else { return cast.notStarted(.tooOld) }
        guard let server = ensureServer() else { return cast.notStarted(.ended("Could not connect to your phone.")) }
        server.requestCast(cast.wish, onLan: true) { [weak self] answer in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch answer {
                    case .asked: break   // the session's own states tell the rest
                    case let .refused(reason): self?.cast.notStarted(.refused(reason))
                    case .occupied: self?.cast.notStarted(.occupied)
                    }
                }
            }
        }
    }

    #if DEBUG
    /// Debug builds only: the Mac asks the phone for an `echo` session. The phone (a debug build) accepts on its own, connects, runs its echo
    /// check and ends the session, which is what this waits for. The gate decides whether it is worth asking at all.
    func startTestSession() {
        guard let client else { return }
        guard let server = ensureServer() else {
            report("No QUIC identity could be made")
            return
        }
        switch QuicGate.outgoing(active: false, onLan: client.lanPeerConnected, caps: client.peerCaps.caps, kindSupported: Self.supportedKinds.contains(.echo)) {
        case .hidden:
            report("The phone does not offer QUIC (an older app, or it has not said so yet)")
        case .refused(.relay):
            report("Needs the phone on the same Wi-Fi (LAN-direct)")
        case let .refused(reason):
            report("Not possible right now (\(reason.rawValue))")
        case .proceed:
            reachedConnected = false
            report("Asking the phone…")
            server.onStateChange = { [weak self] state in
                Task { @MainActor in self?.testStateChanged(state) }
            }
            server.request(.echo, onLan: true)
        }
    }

    /// Sets the status the Settings row shows and prints it (a script can read it from the log: `[QuicTest] …`; fixed sentences only).
    private func report(_ text: String) {
        testStatus = text
        NSLog("[QuicTest] %@", text)   // stderr is unbuffered: a script reading the redirected log sees it at once
    }

    private func testStateChanged(_ state: QuicSession.State) {
        switch state {
        case .idle: break
        case .requested: report("Asking the phone…")
        case .accepted: report("The phone accepted, opening a listener…")
        case .offered: report("Offer sent, waiting for the phone to connect…")
        case .connected:
            reachedConnected = true
            report("Connected, the phone is checking the echo…")
        case let .ended(end):
            switch end {
            case .peerEnded where reachedConnected: report("Completed: the phone's echo check passed and it ended the session")
            // The phone sends `q.end` over the control channel and closes the QUIC connection; the close can reach us first, and then this
            // is how the end looks. A session that was open and then closed counts as completed here (the phone's own log holds the
            // echo verdict); a connection lost for real reads the same, which is why this is a debug aid and not a health signal.
            case .connectionLost where reachedConnected: report("Completed: the session was open and the phone closed it")
            case .peerEnded: report("The phone ended the session before it opened")
            case let .peerRejected(reason): report("The phone refused (\(reason.rawValue))")
            case .acceptTimeout: report("No answer from the phone in time (an older app?)")
            case .offerTimeout: report("The phone never connected")
            case .idleTimeout: report("Ended: nothing happened for 30 s")
            case .linkLost: report("Ended: the LAN link went away")
            case .connectionLost: report("Ended: the connection was lost")
            case .localEnded: report("Ended here")
            case .listenerFailed: report("Ended: the listener could not start")
            }
        }
    }
    #endif

    /// The pairing changed (Unpair): the session ends and the identity is replaced next time.
    func pairingChanged() {
        server?.end()
        server = nil
        serverBox.server = nil
        QuicIdentity.reset()
    }

    private func ensureServer() -> QuicServer? {
        if let server { return server }
        guard let identity = try? QuicIdentity.loadOrCreate() else { return nil }
        var config = QuicSession.Config()
        config.supportedKinds = Self.supportedKinds
        if CastController.isAvailable { config.askedKinds = [.cast] }
        let created = QuicServer(identity: identity, config: config, files: files, send: { [weak self] action in
            Task { @MainActor in self?.deliver(action) }
        })
        created.onFileSaved = { [weak self] url in
            Task { @MainActor in self?.client?.recordReceivedFile(url) }
        }
        created.onFileFailed = { [weak self] in
            Task { @MainActor in self?.client?.reportReceivedFileFailure() }
        }
        created.onCastState = { [weak self] state in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.cast.sessionChanged(state) } }
        }
        created.onCastSaid = { [weak self] said in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.cast.phoneSaid(said) } }
        }
        let picture = cast.window.picture
        #if DEBUG
        picture.onBack = { NSLog("[CastTest] PICTURE back after %d ms", Int($0 * 1000)) }
        picture.onSample = { [decodeMeter] in decodeMeter.take($0, $1, isKey: $2) }
        created.onVideoFrame = { [videoMeter] frame in
            videoMeter.shown(frame)
            picture.show(frame)
        }
        #else
        created.onVideoFrame = { picture.show($0) }
        #endif
        // In order: a hop per event, all on the main queue (separate Tasks may overtake each other).
        created.onFileProgress = { [weak self] progress in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.client?.quicFileProgress(progress) } }
        }
        created.onFileEnded = { [weak self] key in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.client?.quicFileEnded(key) } }
        }
        server = created
        serverBox.server = created
        return created
    }

    private func deliver(_ action: QuicAction) {
        client?.sendCommand(QuicControl.encode(action))
    }
}
