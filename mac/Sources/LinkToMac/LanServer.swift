import Foundation
import Network
import CryptoKit

/// Relay-less **LAN-direct** transport: the Mac is the WebSocket *server* and the phone
/// connects straight to it over the local network (no relay, no TLS). It advertises itself
/// over Bonjour (`_linktomac._tcp`) so the phone can find it after a DHCP address change.
///
/// Security without TLS:
///  - Every content frame is still E2E-encrypted with the pairing key (`ClipCodec`,
///    ChaCha20-Poly1305) — exactly like the relay path — so a LAN sniffer learns nothing and
///    can't forge a `clip`/`cmd`.
///  - A **challenge-response handshake** gates the socket: on connect the Mac sends a random
///    `nonce`; the phone must reply with `HMAC-SHA256(key, nonce)`. Unauthenticated sockets are
///    dropped, so a stranger on the LAN can't occupy the peer slot.
///
/// Concurrency: this is **not** `@MainActor`. All Network.framework objects and mutable state
/// live on a private serial `queue` (which sidesteps the `NWConnection`/Swift-6 `Sendable`
/// friction). Inbound clips/commands are handed back through `@Sendable` callbacks that the
/// owner marshals to the main actor (the pasteboard write + screen lock run there).
final class LanServer: @unchecked Sendable {
    /// Default LAN WebSocket port. Distinct from the daemon's 53123 localhost bridge.
    static let defaultPort: UInt16 = 53124
    static let serviceType = "_linktomac._tcp"

    /// Called (off the main actor) with a decrypted clip received from the phone.
    var onRemoteClip: (@Sendable (String) -> Void)?
    /// Called (off the main actor) with a decrypted remote action (e.g. "lock").
    var onRemoteCommand: (@Sendable (String) -> Void)?
    /// Called (off the main actor) with decrypted phone telemetry JSON (battery + name).
    var onRemoteStat: (@Sendable (String) -> Void)?
    /// Called (off the main actor) with a decrypted mirrored-notification JSON payload.
    var onRemoteNote: (@Sendable (String) -> Void)?
    /// Called (off the main actor) with a decrypted mirrored-SMS batch/delta JSON payload.
    var onRemoteSms: (@Sendable (String) -> Void)?
    /// Called (off the main actor) with a decrypted `file` plaintext (a phone clipboard image).
    var onRemoteFile: (@Sendable (Data) -> Void)?
    /// Called when the authenticated peer connects/disconnects (for UI/status aggregation).
    var onPeerChange: (@Sendable (Bool) -> Void)?

    private let port: UInt16
    /// Re-read on every handshake so an unpair (fresh key/room) is picked up without a restart.
    private let pairingProvider: @Sendable () -> Pairing?

    private let queue = DispatchQueue(label: "dev.grkn.LinkToMac.lan")
    private var listener: NWListener?
    /// The **authenticated** live peer. Only `verifyAuth` ever assigns this — an inbound
    /// socket must prove the pairing key before it can occupy (or evict) the peer slot.
    private var connection: NWConnection?
    /// The newest inbound socket that has not yet authenticated. It gets the hello/auth
    /// exchange (and a deadline) but is served nothing else.
    private var pending: NWConnection?
    private var pendingChallenge: Data?
    private var running = false

    /// How long an inbound socket may sit unauthenticated before being dropped.
    private static let authTimeout: TimeInterval = 5

    init(port: UInt16 = LanServer.defaultPort, pairingProvider: @escaping @Sendable () -> Pairing?) {
        self.port = port
        self.pairingProvider = pairingProvider
    }

    // MARK: - Lifecycle

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            startListener()
        }
    }

    func stop() {
        queue.async { [self] in
            running = false
            pending?.cancel()
            pending = nil
            pendingChallenge = nil
            // Report the disconnect before nil'ing: cancel()'s .cancelled callback runs after
            // `connection` is already nil, so dropIfCurrent can't fire onPeerChange for us.
            if connection != nil { onPeerChange?(false) }
            connection?.cancel()
            connection = nil
            listener?.cancel()
            listener = nil
        }
    }

    /// Drops the phone's socket but keeps listening: the phone may have vanished without a goodbye (stage 2.11). One that is there dials again
    /// within a second or two.
    func dropPeer() {
        queue.async { [self] in
            guard let peer = connection else { return }
            connection = nil   // first, so the socket's own .cancelled does not report the same loss again
            onPeerChange?(false)
            peer.cancel()
        }
    }

    /// The app is about to exit: closes the phone's socket properly and waits for that, at most `timeout`. Without it a quit (or an update's
    /// relaunch) of the released app never reached the phone, which then believed in the dead link until its own ping timed out, up to two
    /// minutes, and failed every file it sent meanwhile. Blocks the caller; the server does not start again.
    func sayGoodbye(timeout: TimeInterval = 0.5) {
        let closed = DispatchSemaphore(value: 0)
        queue.async { [self] in
            running = false
            listener?.cancel()
            listener = nil
            pending?.cancel()
            pending = nil
            guard let peer = connection else { closed.signal(); return }
            connection = nil
            peer.stateUpdateHandler = { state in
                switch state {
                case .cancelled, .failed: closed.signal()
                default: break
                }
            }
            let close = NWProtocolWebSocket.Metadata(opcode: .close)
            close.closeCode = .protocolCode(.goingAway)
            peer.send(content: nil, contentContext: .init(identifier: "close", metadata: [close]), isComplete: true,
                      completion: .contentProcessed { _ in peer.cancel() })
        }
        _ = closed.wait(timeout: .now() + timeout)
    }

    /// Restart to re-advertise under a (possibly) new pairing-derived service id after a re-pair.
    func reload() {
        queue.async { [self] in
            guard running else { return }
            pending?.cancel()
            pending = nil
            pendingChallenge = nil
            if connection != nil { onPeerChange?(false) }
            connection?.cancel()
            connection = nil
            listener?.cancel()
            listener = nil
            startListener()
        }
    }

    private func startListener() {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options(.version13)
        ws.autoReplyPing = true // answer the phone's keepalive pings at the protocol layer
        // A clipboard image `file` frame is ~1 MB (vs a few bytes for text); the default message
        // size caps it and the frame is silently dropped. Allow the full relay payload + headroom.
        ws.maximumMessageSize = 4 * 1024 * 1024
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else {
            // Port busy (stale process, quick relaunch) used to leave LAN dead until app
            // restart — `running` stayed true so start()'s guard blocked any retry.
            log("failed to create listener on :\(port); retrying in 3s")
            scheduleListenerRetry()
            return
        }
        listener.service = NWListener.Service(
            type: LanServer.serviceType,
            txtRecord: txtRecord()
        )
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.log("listening on :\(self.port), advertising \(LanServer.serviceType)")
            case let .failed(error):
                self.log("listener failed: \(error)")
                if self.listener === listener {
                    listener.cancel()
                    self.listener = nil
                    self.scheduleListenerRetry()
                }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    /// Rebuild the listener shortly after a creation failure / `.failed`, while still running.
    private func scheduleListenerRetry() {
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.running, self.listener == nil else { return }
            self.startListener()
        }
    }

    /// Bonjour TXT: `rid` lets the phone pick *its* paired Mac on a multi-Mac LAN; `name` is shown in UI.
    private func txtRecord() -> NWTXTRecord {
        var txt = NWTXTRecord()
        if let room = pairingProvider()?.room { txt["rid"] = LanServer.serviceId(room: room) }
        txt["name"] = Host.current().localizedName ?? "Mac"
        return txt
    }

    /// Stable per-pairing id = base64url(SHA256(room))[:16]. The phone derives the same from its
    /// stored room and only connects to a matching advertisement.
    static func serviceId(room: String) -> String {
        let digest = SHA256.hash(data: Data(room.utf8))
        let b64 = Data(digest).base64EncodedString()
        let urlSafe = b64.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return String(urlSafe.prefix(16))
    }

    // MARK: - Connection handling

    private func accept(_ conn: NWConnection) {
        // An unauthenticated newcomer only ever displaces another *pending* socket. The
        // authenticated peer keeps its slot until the newcomer proves the pairing key
        // (newest-wins moves to `verifyAuth`) — otherwise any LAN host could evict the
        // phone just by connecting to the Bonjour-advertised port.
        pending?.cancel()
        pending = conn
        pendingChallenge = nil
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.sendHello(conn)
            case .failed, .cancelled: self.dropIfCurrent(conn)
            default: break
            }
        }
        conn.start(queue: queue)
        receive(on: conn)
    }

    private func dropIfCurrent(_ conn: NWConnection) {
        if conn === pending {
            pending = nil
            pendingChallenge = nil
        }
        if conn === connection {
            connection = nil
            onPeerChange?(false)
        }
    }

    private func sendHello(_ conn: NWConnection) {
        guard conn === pending else { return }
        var nonce = Data(count: 16)
        let status = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else {
            // Never challenge with a predictable (all-zero) nonce — drop the connection instead.
            log("SecRandomCopyBytes failed (\(status)); refusing connection")
            conn.cancel()
            return
        }
        pendingChallenge = nonce
        send(["t": "hello", "nonce": nonce.base64EncodedString()], on: conn)
        // A peer that never answers the challenge must not camp in the pending slot.
        queue.asyncAfter(deadline: .now() + LanServer.authTimeout) { [weak self] in
            guard let self, conn === self.pending else { return }
            self.log("dropping unauthenticated connection (auth timeout)")
            conn.cancel() // its .cancelled state clears the slot via dropIfCurrent
        }
    }

    private func receive(on conn: NWConnection) {
        conn.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            if error != nil { self.dropIfCurrent(conn); return }
            let isText = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata)?.opcode == .text
            if isText, let data = content { self.handle(data, on: conn) }
            // Keep receiving while this connection is the live peer or the pending one.
            if conn === self.connection || conn === self.pending { self.receive(on: conn) }
        }
    }

    private func handle(_ data: Data, on conn: NWConnection) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let t = obj["t"] as? String else { return }

        // The only frame a pending (unauthenticated) socket may send is the auth proof.
        if t == "auth" {
            guard conn === pending else { return }
            verifyAuth(proof: obj["proof"] as? String, on: conn)
            return
        }
        // Everything else is served exclusively to the authenticated live peer.
        guard conn === connection else { return }

        switch t {
        case "clip":
            guard let key = pairingProvider()?.key,
                  let nonce = obj["nonce"] as? String, let ct = obj["ct"] as? String,
                  let text = ClipCodec.decode(nonce: nonce, ct: ct, keyBase64: key, type: "clip") else { return }
            onRemoteClip?(text)
        case "cmd":
            guard let key = pairingProvider()?.key,
                  let nonce = obj["nonce"] as? String, let ct = obj["ct"] as? String,
                  let action = ClipCodec.decode(nonce: nonce, ct: ct, keyBase64: key, type: "cmd") else { return }
            onRemoteCommand?(action)
        case "stat":
            guard let key = pairingProvider()?.key,
                  let nonce = obj["nonce"] as? String, let ct = obj["ct"] as? String,
                  let json = ClipCodec.decode(nonce: nonce, ct: ct, keyBase64: key, type: "stat") else { return }
            onRemoteStat?(json)
        case "note":
            guard let key = pairingProvider()?.key,
                  let nonce = obj["nonce"] as? String, let ct = obj["ct"] as? String,
                  let json = ClipCodec.decode(nonce: nonce, ct: ct, keyBase64: key, type: "note") else { return }
            onRemoteNote?(json)
        case "sms":
            guard let key = pairingProvider()?.key,
                  let nonce = obj["nonce"] as? String, let ct = obj["ct"] as? String,
                  let json = ClipCodec.decode(nonce: nonce, ct: ct, keyBase64: key, type: "sms") else { return }
            onRemoteSms?(json)
        case "file":
            guard let key = pairingProvider()?.key,
                  let nonce = obj["nonce"] as? String, let ct = obj["ct"] as? String,
                  let payload = ClipCodec.decodeData(nonce: nonce, ct: ct, keyBase64: key, type: "file") else { return }
            onRemoteFile?(payload)
        case "ping":
            send(["t": "pong"], on: conn)
        default:
            break
        }
    }

    private func verifyAuth(proof: String?, on conn: NWConnection) {
        guard let proof, let proofData = Data(base64Encoded: proof),
              let nonce = pendingChallenge, let keyB64 = pairingProvider()?.key,
              let keyData = Data(base64Encoded: keyB64), keyData.count == 32 else {
            log("auth rejected (malformed)"); conn.cancel(); return
        }
        let key = SymmetricKey(data: keyData)
        // Constant-time verification.
        guard HMAC<SHA256>.isValidAuthenticationCode(proofData, authenticating: nonce, using: key) else {
            log("auth rejected (bad proof)"); conn.cancel(); return
        }
        // Proven: NOW newest-wins applies — the fresh socket replaces the previous peer.
        // Reassign before cancelling the old one so its .cancelled → dropIfCurrent no-ops
        // instead of firing a spurious onPeerChange(false).
        let previous = connection
        connection = conn
        pending = nil
        pendingChallenge = nil
        previous?.cancel()
        log("peer authenticated")
        send(["t": "ready"], on: conn)
        onPeerChange?(true)
    }

    // MARK: - Sending

    /// Encrypt + send a local clip to the authenticated phone. No-op if no peer / bad key.
    func sendClip(_ text: String) {
        queue.async { [self] in
            // `connection` is only ever assigned by verifyAuth, so non-nil implies authed.
            guard let conn = connection, !text.isEmpty,
                  let key = pairingProvider()?.key,
                  let (nonce, ct) = ClipCodec.encode(text, keyBase64: key, type: "clip") else { return }
            send(["t": "clip", "nonce": nonce, "ct": ct], on: conn)
        }
    }

    /// Encrypt + send a telemetry payload (e.g. battery) to the authenticated phone. Mirrors
    /// `sendClip`; no-op if no peer / bad key.
    func sendStat(_ payload: String) {
        queue.async { [self] in
            guard let conn = connection, !payload.isEmpty,
                  let key = pairingProvider()?.key,
                  let (nonce, ct) = ClipCodec.encode(payload, keyBase64: key, type: "stat") else { return }
            send(["t": "stat", "nonce": nonce, "ct": ct], on: conn)
        }
    }

    /// Encrypt + send a command (`cmd`) to the authenticated phone: the Mac → phone direction of a frame type that
    /// used to travel phone → Mac only. Mirrors `sendStat`; no-op if no peer / bad key / empty action. It returns
    /// nothing on purpose: the answer to "is the phone reachable" is `RelayClient.lanPeerConnected`, and a synchronous
    /// result from this serial queue would need `queue.sync`.
    func sendCommand(_ action: String) {
        queue.async { [self] in
            guard let conn = connection,
                  let key = pairingProvider()?.key,
                  let frame = CommandFrame.make(action: action, keyBase64: key) else { return }
            send(frame, on: conn)
        }
    }

    /// Encrypt + send an SMS reply request (`{"op":"send",…}`) to the authenticated phone.
    /// Mirrors `sendStat`; no-op if no peer / bad key.
    func sendSms(_ payload: String) {
        queue.async { [self] in
            guard let conn = connection, !payload.isEmpty,
                  let key = pairingProvider()?.key,
                  let (nonce, ct) = ClipCodec.encode(payload, keyBase64: key, type: "sms") else { return }
            send(["t": "sms", "nonce": nonce, "ct": ct], on: conn)
        }
    }

    /// Encrypt + send an assembled `file` plaintext (header + image bytes) to the
    /// authenticated phone. Mirrors `sendClip`; no-op if no peer / bad key.
    func sendFile(_ payload: Data) {
        queue.async { [self] in
            guard let conn = connection, !payload.isEmpty,
                  let key = pairingProvider()?.key,
                  let (nonce, ct) = ClipCodec.encodeData(payload, keyBase64: key, type: "file") else { return }
            send(["t": "file", "nonce": nonce, "ct": ct], on: conn)
        }
    }

    private func send(_ message: [String: Any], on conn: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "send", metadata: [metadata])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func log(_ message: String) {
        #if DEBUG
        print("[LanServer] \(message)")
        #endif
    }
}
