import Darwin
import Foundation
import Testing

/// The real server (Network.framework QUIC listener + the session rules) against the Rust client of the phone side
/// (`mobile/native-src/quic-core/examples/echo_client.rs`), over localhost. Build the client first (`mac/scripts/quic-it.sh` does):
/// without `target/debug/examples/echo_client` these tests are skipped, so a Mac-only checkout still runs the unit tests.
///
/// The Mac side is driven exactly as the app drives it (`QuicServer.receive` with a phone's `q.req`, the offer read back from the
/// actions it sends), only the relay/LAN transport in between is missing. The `echo` kind exists in Debug builds only, which is what
/// `xcodebuild test` builds.

private let echoClientURL: URL? = {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // mac
        .deletingLastPathComponent()  // repo root
    let url = root.appendingPathComponent("mobile/native-src/quic-core/target/debug/examples/echo_client")
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
}()

/// The production phone client (`quic_core::client::Client`) driven from the command line (`examples/session_client.rs`).
private let sessionClientURL: URL? = {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // mac
        .deletingLastPathComponent()  // repo root
    let url = root.appendingPathComponent("mobile/native-src/quic-core/target/debug/examples/session_client")
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
}()

private final class ActionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [QuicAction] = []
    func add(_ action: QuicAction) { lock.lock(); items.append(action); lock.unlock() }
    var all: [QuicAction] { lock.lock(); defer { lock.unlock() }; return items }
}

private func waitFor(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return condition()
}

/// One server with a throwaway Keychain identity, and the client binary.
private final class Harness: @unchecked Sendable {
    let label = "dev.grkn.LinkToMac.test/quic-it-\(UUID().uuidString)"
    let name = "LinkToMacIT-\(UUID().uuidString)"
    let sid = UUID().uuidString.lowercased()
    let identity: QuicIdentity
    let actions = ActionBox()
    let states = StateLog()
    let server: QuicServer

    init(options: QuicListener.Options = QuicListener.Options(preferredPort: 0),
         config: QuicSession.Config = QuicSession.Config(),
         files: QuicFileInbox? = nil,
         kinds: Set<QuicKind> = [.echo]) throws {
        identity = try QuicIdentity.loadOrCreate(label: label, commonName: name)
        var config = config
        config.supportedKinds = kinds
        let box = actions
        server = QuicServer(identity: identity, config: config, options: options, files: files, send: { box.add($0) })
        let log = states
        server.onStateChange = { log.add($0) }
    }

    func close() {
        server.end()
        Thread.sleep(forTimeInterval: 0.2)
        QuicIdentity.reset(label: label, commonName: name)
    }

    /// A phone's `q.req` for the echo kind; returns the Mac's offer.
    func request() -> QuicOffer? {
        server.receive(.request(sid: sid, kind: .echo), onLan: true)
        var offer: QuicOffer?
        _ = waitFor(5) {
            for case let .offer(o) in actions.all { offer = o }
            return offer != nil
        }
        return offer
    }

    func state() -> QuicSession.State {
        let done = DispatchSemaphore(value: 0)
        let box = StateBox()
        server.state { box.value = $0; done.signal() }
        _ = done.wait(timeout: .now() + 2)
        return box.value
    }

    func waitForState(_ seconds: Double, _ wanted: QuicSession.State) -> Bool { waitFor(seconds) { state() == wanted } }

    func client(_ scenario: String, _ offer: QuicOffer, extra: [String] = [], production: Bool = false) -> Process {
        let process = Process()
        process.executableURL = production ? sessionClientURL : echoClientURL
        process.arguments = ["--addr", "127.0.0.1:\(offer.port)", "--fp", offer.fp, "--tok", offer.tok, "--scenario", scenario] + extra
        return process
    }

    /// Runs the client to completion: its exit status and its RESULT line.
    func run(_ scenario: String, _ offer: QuicOffer, extra: [String] = [], limit: Double = 60, production: Bool = false) -> (passed: Bool, line: String) {
        let process = client(scenario, offer, extra: extra, production: production)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (false, "could not start the client: \(error)") }
        let finished = waitFor(limit) { !process.isRunning }
        if !finished { process.terminate() }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let line = text.split(separator: "\n").last(where: { $0.hasPrefix("RESULT") }).map(String.init) ?? text
        return (finished && process.terminationStatus == 0 && line.contains(" PASS "), line)
    }

    /// True while THIS process still has a UDP socket on `port`.
    func listening(on port: Int) -> Bool {
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-a", "-p", "\(getpid())", "-iUDP:\(port)"]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        lsof.standardError = FileHandle.nullDevice
        guard (try? lsof.run()) != nil else { return false }
        lsof.waitUntilExit()
        return !pipe.fileHandleForReading.readDataToEndOfFile().isEmpty
    }
}

private final class StateBox: @unchecked Sendable { var value: QuicSession.State = .idle }

private final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [QuicSession.State] = []
    func add(_ state: QuicSession.State) { lock.lock(); items.append(state); lock.unlock() }
    var all: [QuicSession.State] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite(.serialized, .enabled(if: echoClientURL != nil, "build the Rust client first: mac/scripts/quic-it.sh"), .timeLimit(.minutes(3)))
struct QuicListenerIntegrationTests {
    @Test func theRightFingerprintAndTokenOpenASessionThatEchoes() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        #expect(offer.port > 0)
        #expect(offer.fp == h.identity.fingerprint)
        let result = h.run("happy", offer)
        #expect(result.passed, "\(result.line)")
        // The client closed the connection itself: the Mac notices and ends the session.
        #expect(h.waitForState(5, .ended(.connectionLost)), "state \(h.state())")
        #expect(!h.listening(on: offer.port))
    }

    @Test func aDatagramThatArrivesBeforeTheTokenIsDropped() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("early-datagram", offer)
        #expect(result.passed, "\(result.line)")
    }

    @Test func aWrongTokenIsRefusedInBandAndTheOfferStaysValid() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let refused = h.run("wrong-tok", offer)
        #expect(refused.passed, "\(refused.line)")
        #expect(h.state() == .offered)
        let accepted = h.run("happy", offer)
        #expect(accepted.passed, "\(accepted.line)")
    }

    @Test func aWrongFingerprintNeverGetsPastTheHandshakeAndTheListenerKeepsServing() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let refused = h.run("wrong-fp", offer)
        #expect(refused.passed, "\(refused.line)")
        let accepted = h.run("happy", offer)
        #expect(accepted.passed, "\(accepted.line)")
    }

    @Test func manyMoreStreamsThanTheInitialLimitNeverBlock() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("streams", offer, extra: ["--count", "5000"], limit: 120)
        #expect(result.passed, "\(result.line)")
    }

    @Test func withoutRaisingTheCreditTheSenderStallsAtTheInitialLimit() throws {
        var options = QuicListener.Options(preferredPort: 0)
        options.raiseStreamCredit = false
        let h = try Harness(options: options)
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("streams", offer, extra: ["--count", "3000", "--expect-block"], limit: 60)
        #expect(result.passed, "\(result.line)")
        let at = result.line.components(separatedBy: "stalled at stream ").last?.split(separator: " ").first.flatMap { Int($0) }
        #expect((900 ... 1100).contains(at ?? -1), "\(result.line)")
    }

    @Test func aHugeInitialLimitIsClippedAt4096() throws {
        // Stage 0.5 finding 14: asking for a limit that is practically unlimited does not help, the connection stalls at 4096.
        var options = QuicListener.Options(preferredPort: 0)
        options.raiseStreamCredit = false
        options.initialMaxStreamsUnidirectional = 1 << 40
        let h = try Harness(options: options)
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("streams", offer, extra: ["--count", "6000", "--expect-block"], limit: 90)
        #expect(result.passed, "\(result.line)")
        let at = result.line.components(separatedBy: "stalled at stream ").last?.split(separator: " ").first.flatMap { Int($0) }
        #expect((4000 ... 4200).contains(at ?? -1), "\(result.line)")
    }

    @Test func aTakenPreferredPortIsReplacedByAFreeOneThatTheOfferReports() throws {
        // Hold a UDP port on both address families so the listener cannot share it.
        func hold(family: Int32, port: UInt16) -> Int32? {
            let fd = socket(family, SOCK_DGRAM, 0)
            guard fd >= 0 else { return nil }
            var ok = false
            if family == AF_INET {
                var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
                ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
            } else {
                var a = sockaddr_in6(); a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = port.bigEndian
                ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } } == 0
            }
            if !ok { close(fd); return nil }
            return fd
        }
        // A free port: bind to 0 and read it back.
        let probe = socket(AF_INET, SOCK_DGRAM, 0)
        var any = sockaddr_in(); any.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); any.sin_family = sa_family_t(AF_INET)
        _ = withUnsafePointer(to: &any) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var bound = sockaddr_in(); var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(probe, $0, &length) } }
        let taken = UInt16(bigEndian: bound.sin_port)
        close(probe)
        let v4 = try #require(hold(family: AF_INET, port: taken))
        let v6 = hold(family: AF_INET6, port: taken)
        defer { close(v4); if let v6 { close(v6) } }

        let h = try Harness(options: QuicListener.Options(preferredPort: taken))
        defer { h.close() }
        let offer = try #require(h.request())
        #expect(offer.port != Int(taken), "the offer still names the taken port")
        let result = h.run("happy", offer)
        #expect(result.passed, "\(result.line)")
    }

    @Test func aSecondConnectionWithTheSameTokenAndASecondRequestAreRefused() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        // Another request while this session is open: busy, the session is untouched. (Asked first: once the client below has
        // finished and closed, the session is over and a new request would rightly be served.)
        let otherSid = UUID().uuidString.lowercased()
        h.server.receive(.request(sid: otherSid, kind: .echo), onLan: true)
        #expect(waitFor(3) { h.actions.all.contains(.reject(sid: otherSid, reason: .busy)) })
        #expect(h.state() == .offered)
        let second = h.run("second-conn", offer)
        #expect(second.passed, "\(second.line)")
    }

    @Test func endingTheSessionTellsThePhoneInBandAndFreesThePort() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let process = h.client("hold", offer, extra: ["--wait", "20"])
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        #expect(h.waitForState(10, .connected), "state \(h.state())")
        h.server.end()
        #expect(waitFor(10) { !process.isRunning })
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0 && line.contains(" PASS "), "\(line)")
        #expect(h.actions.all.contains(.end(sid: h.sid)))
        #expect(waitFor(5) { !h.listening(on: offer.port) })
    }

    @Test func thePhoneEndingFreesTheMacsSideEvenIfItStaysConnected() throws {
        // Network.framework cannot make the peer see a close, and a phone that sent `q.end` may well keep its connection a moment longer:
        // the Mac must release its own side regardless (the plan: "the Mac frees its local resources on its own").
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let process = h.client("linger", offer, extra: ["--wait", "8"])
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        #expect(h.waitForState(10, .connected), "state \(h.state())")
        h.server.receive(.end(sid: h.sid), onLan: true)
        #expect(h.waitForState(3, .ended(.peerEnded)))
        #expect(waitFor(4) { !h.listening(on: offer.port) }, "the Mac still holds the UDP port")
        #expect(process.isRunning, "the client was meant to still be connected while the Mac released its side")
    }

    @Test func anOfferNobodyUsesExpiresAndFreesThePort() throws {
        var config = QuicSession.Config()
        config.offerValidMs = 1500
        let h = try Harness(config: config)
        defer { h.close() }
        let offer = try #require(h.request())
        #expect(h.waitForState(5, .ended(.offerTimeout)), "state \(h.state())")
        #expect(h.actions.all.contains(.end(sid: h.sid)))
        #expect(waitFor(5) { !h.listening(on: offer.port) })
    }

    @Test func trafficKeepsASessionAliveAndSilenceEndsIt() throws {
        var config = QuicSession.Config()
        config.idleMs = 3000
        let h = try Harness(config: config)
        defer { h.close() }
        let offer = try #require(h.request())
        // Six echoed lines over six seconds (twice the idle limit), then silence.
        let result = h.run("chatter", offer, limit: 40)
        #expect(result.passed, "\(result.line)")
        #expect(h.state() == .ended(.idleTimeout))
    }

    @Test func aSessionIdleForThirtySecondsEndsAndFreesThePort() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("idle", offer, limit: 60)
        #expect(result.passed, "\(result.line)")
        #expect(h.state() == .ended(.idleTimeout))
        #expect(waitFor(5) { !h.listening(on: offer.port) })
    }
}


/// The same server against the client that actually ships (the library the phone's JNI layer wraps), not the protocol probe above.
@Suite(.serialized, .enabled(if: sessionClientURL != nil, "build the Rust examples first: mac/scripts/quic-it.sh"), .timeLimit(.minutes(3)))
struct QuicProductionClientIntegrationTests {
    @Test func theShippingClientOpensASessionAndEchoes() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("happy", offer, production: true)
        #expect(result.passed, "\(result.line)")
        #expect(h.waitForState(5, .ended(.connectionLost)), "state \(h.state())")
    }

    @Test func theShippingClientReportsAWrongFingerprintAsSuch() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("wrong-fp", offer, production: true)
        #expect(result.passed, "\(result.line)")
        #expect(h.run("happy", offer, production: true).passed, "the listener must keep serving after a refused handshake")
    }

    @Test func theShippingClientReportsAWrongTokenAsRefusedAndTheOfferStaysValid() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("wrong-tok", offer, production: true)
        #expect(result.passed, "\(result.line)")
        #expect(h.state() == .offered)
        let accepted = h.run("happy", offer, production: true)
        #expect(accepted.passed, "\(accepted.line)")
    }

    @Test func theShippingClientOpensMoreStreamsThanTheInitialLimit() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let result = h.run("streams", offer, extra: ["--count", "2500"], limit: 120, production: true)
        #expect(result.passed, "\(result.line)")
    }

    @Test func theLinkGoingAwayEndsTheSessionTellsThePhoneAndFreesThePort() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let process = h.client("end", offer, extra: ["--wait", "20"], production: true)
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        #expect(h.waitForState(10, .connected), "state \(h.state())")
        h.server.linkLost()
        #expect(h.waitForState(3, .ended(.linkLost)), "state \(h.state())")
        #expect(waitFor(10) { !process.isRunning })
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0 && line.contains(" PASS "), "\(line)")   // the phone got END
        #expect(h.actions.all.contains(.end(sid: h.sid)))
        #expect(waitFor(5) { !h.listening(on: offer.port) })
    }

    @Test func theShippingClientLearnsThatTheMacEndedTheSession() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        let process = h.client("end", offer, extra: ["--wait", "20"], production: true)
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        #expect(h.waitForState(10, .connected), "state \(h.state())")
        h.server.end()
        #expect(waitFor(10) { !process.isRunning })
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0 && line.contains(" PASS "), "\(line)")
    }

    @Test func aSessionTheMacAskedForGoesThroughAcceptAndOfferAndTheShippingClientConnects() throws {
        let h = try Harness()
        defer { h.close() }
        h.server.request(.echo, onLan: true)
        var asked: String?
        #expect(waitFor(5) {
            for case let .request(sid, kind, _) in h.actions.all where kind == .echo { asked = sid }
            return asked != nil
        })
        let sid = try #require(asked)
        #expect(h.state() == .requested)
        // The phone's accept, as it would arrive over the control channel.
        h.server.receive(.accept(sid: sid), onLan: true)
        var offer: QuicOffer?
        #expect(waitFor(5) {
            for case let .offer(o) in h.actions.all { offer = o }
            return offer != nil
        })
        let result = h.run("happy", try #require(offer), production: true)
        #expect(result.passed, "\(result.line)")
    }

    /// The Mac asks for the phone's screen and the phone says yes: the offer a client connects with.
    private func castOffer(_ h: Harness) throws -> QuicOffer {
        h.server.requestCast(VideoWish(), onLan: true) { _ in }
        var asked: String?
        #expect(waitFor(5) {
            for case let .request(sid, kind, _) in h.actions.all where kind == .cast { asked = sid }
            return asked != nil
        })
        h.server.receive(.accept(sid: try #require(asked)), onLan: true)
        var offer: QuicOffer?
        #expect(waitFor(5) {
            for case let .offer(o) in h.actions.all { offer = o }
            return offer != nil
        })
        return try #require(offer)
    }

    private final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [VideoFrame] = []
        func add(_ frame: VideoFrame) { lock.withLock { items.append(frame) } }
        var all: [VideoFrame] { lock.withLock { items } }
    }

    private func castHarness() throws -> (Harness, Frames) {
        var config = QuicSession.Config()
        config.askedKinds = [.cast]
        let h = try Harness(config: config), frames = Frames()
        h.server.onVideoFrame = { frames.add($0) }
        return (h, frames)
    }

    /// Stage 3.4: three times what Network.framework allows by itself (4096 streams), every frame whole and in order.
    @Test func twelveThousandFramesArriveInOrderWithoutRunningOutOfStreams() throws {
        let (h, frames) = try castHarness()
        defer { h.close() }
        let process = h.client("frames", try castOffer(h), extra: ["--count", "12000", "--wait", "20"], production: true)
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        #expect(waitFor(60) { frames.all.count == 12000 }, "\(frames.all.count) of 12000 frames, state \(h.state())")
        h.server.endCast()
        #expect(waitFor(10) { !process.isRunning })
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(line.contains(" PASS "), "\(line)")
        let all = frames.all
        #expect(all.map(\.number) == Array(0 ..< 12000))
        #expect(all.allSatisfy { $0.isKey == ($0.number % 600 == 0) && $0.data.count == ($0.isKey ? 20_000 : 2_000) })
        #expect(all.allSatisfy { frame in frame.data.prefix(50).enumerated().allSatisfy { $1 == UInt8(truncatingIfNeeded: $0 * 31 + Int(frame.number)) } })
    }

    @Test func aFrameTakenBackHalfWayIsNotShownAndAKeyFrameIsAskedFor() throws {
        let (h, frames) = try castHarness()
        defer { h.close() }
        let offer = try castOffer(h)
        let process = h.client("frame-cut", offer)
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        #expect(waitFor(10) { frames.all.count == 2 }, "\(frames.all.map(\.number))")
        h.server.endCast()
        #expect(waitFor(15) { !process.isRunning })
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(line.contains(" PASS "), "\(line)")
        #expect(frames.all.map(\.number) == [0, 3])
    }

    @Test func whatThePhoneSaysAboutItsPictureArrivesBeforeTheEndItExplains() throws {
        let (h, _) = try castHarness()
        let said = Locked<[String]>([])
        h.server.onCastSaid = { state in said.mutate { $0.append(state.line) } }
        h.server.onCastState = { state in if case .ended = state { said.mutate { $0.append("ended") } } }
        let process = h.client("say", try castOffer(h), extra: ["--wait", "10"], production: true)
        try process.run()
        #expect(waitFor(15) { said.value.last == "ended" }, "\(said.value)")
        #expect(said.value == [#"STATE {"visible":false}"#, #"STATE {"end":"screen_off"}"#, "ended"], "a line nobody knows is left out")
        #expect(waitFor(10) { !process.isRunning })
    }

    @Test func anotherWishReachesThePhoneWhileItShowsItsScreen() throws {
        let (h, _) = try castHarness()
        defer { h.close() }
        let process = h.client("wish", try castOffer(h), extra: ["--wait", "10"], production: true)
        let pipe = Pipe()
        process.standardOutput = pipe
        h.server.changeCast(VideoWish())   // not shown yet: goes nowhere
        try process.run()
        #expect(h.waitForState(10, .connected))
        var wish = VideoWish()
        (wish.maxRes, wish.adapt) = (720, false)
        h.server.changeCast(wish)
        #expect(waitFor(10) { !process.isRunning })
        let line = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(line.contains(" PASS ") && line.contains(#"WISH {"adapt":false,"codecs":["h264"],"fps":60,"max_res":720}"#), "\(line)")
    }

    /// Only a session that shows the screen takes frames; elsewhere their streams are read to the end, counted and dropped.
    @Test func framesInAnotherKindOfSessionGoNowhere() throws {
        let h = try Harness(), frames = Frames()
        defer { h.close() }
        h.server.onVideoFrame = { frames.add($0) }
        let result = h.run("streams", try #require(h.request()), extra: ["--count", "50"], production: true)
        #expect(result.passed, "\(result.line)")
        #expect(frames.all.isEmpty)
    }

    @Test func everyStateChangeIsReportedOnceAndInOrder() throws {
        let h = try Harness()
        defer { h.close() }
        let offer = try #require(h.request())
        // An event that changes nothing (an accept nobody may send to a phone-asked session) must not be reported as a change.
        h.server.receive(.accept(sid: h.sid), onLan: true)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(h.run("happy", offer, production: true).passed)
        #expect(h.waitForState(5, .ended(.connectionLost)))
        let seen = h.states.all
        #expect(seen == [.accepted, .offered, .connected, .ended(.connectionLost)], "\(seen)")
    }

    @Test func askingWhileThePhoneIsNotOnTheLanOrWhileBusyDoesNotStartASecondRequest() throws {
        let h = try Harness()
        defer { h.close() }
        h.server.request(.echo, onLan: false)          // off the LAN: nothing is asked
        Thread.sleep(forTimeInterval: 0.3)
        #expect(h.actions.all.isEmpty && h.state() == .idle)
        h.server.request(.echo, onLan: true)
        #expect(waitFor(5) { h.state() == .requested })
        let before = h.actions.all.count
        h.server.request(.echo, onLan: true)           // busy: the first request stays the only one
        Thread.sleep(forTimeInterval: 0.3)
        #expect(h.actions.all.count == before)
    }
}

// MARK: - files the phone sends (stage 2.4)

private struct IntegrationProbe: QuicVolumeProbe {
    let qpartDir: URL
    var partial: QuicFileReceiverRules.Volume
    var destination: QuicFileReceiverRules.Volume
    func volume(at url: URL) -> QuicFileReceiverRules.Volume? { url.path.hasPrefix(qpartDir.path) ? partial : destination }
}

private final class SavedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []
    private var failures = 0
    func add(_ url: URL) { lock.lock(); items.append(url); lock.unlock() }
    func fail() { lock.lock(); failures += 1; lock.unlock() }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return items }
    var failed: Int { lock.lock(); defer { lock.unlock() }; return failures }
}

/// The real Mac listener and the real file receiver (`QuicFileInbox` on temporary folders) against the Rust sender over localhost. The disks
/// are stand-ins (free space is set per test), everything else is real: Network.framework streams, the header decoder, the `.qpart` file, the
/// final move.
@Suite(.serialized, .enabled(if: echoClientURL != nil, "build the Rust client first: mac/scripts/quic-it.sh"), .timeLimit(.minutes(5)))
struct QuicFileReceiveIntegrationTests {
    private final class Rig: @unchecked Sendable {
        let root: URL
        let qpartDir: URL
        let saveDir: URL
        let saved = SavedBox()
        let harness: Harness
        let inbox: QuicFileInbox

        init(partial: QuicFileReceiverRules.Volume = .init(id: "A", free: .max / 2),
             destination: QuicFileReceiverRules.Volume = .init(id: "A", free: .max / 2),
             reusing earlier: Rig? = nil,
             config: QuicSession.Config = QuicSession.Config(),
             mover: @escaping QuicFileInbox.Mover = QuicFileInbox.systemMover) throws {
            root = earlier?.root ?? FileManager.default.temporaryDirectory.appendingPathComponent("l2m-qfile-it-\(UUID().uuidString)", isDirectory: true)
            qpartDir = root.appendingPathComponent("inbox", isDirectory: true)
            saveDir = root.appendingPathComponent("save", isDirectory: true)
            let save = saveDir
            let created = QuicFileInbox(directory: qpartDir, destination: { save },
                                        probe: IntegrationProbe(qpartDir: qpartDir, partial: partial, destination: destination), mover: mover)
            inbox = created
            harness = try Harness(config: config, files: created)
            let box = saved
            harness.server.onFileSaved = { box.add($0) }
            harness.server.onFileFailed = { box.fail() }
        }

        func close(keepingFiles: Bool = false) {
            harness.close()
            if !keepingFiles { try? FileManager.default.removeItem(at: root) }
        }

        func qpart(_ id: String) -> URL { qpartDir.appendingPathComponent("\(id).qpart") }

        /// Starts a session and runs one client scenario against it.
        func run(_ scenario: String, _ extra: [String], limit: Double = 90) -> (passed: Bool, line: String) {
            guard let offer = harness.request() else { return (false, "no offer") }
            return harness.run(scenario, offer, extra: extra, limit: limit)
        }
    }

    private func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(($0 &* 31 &+ 7) % 251) })
    }

    private func leftovers(_ rig: Rig) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: rig.qpartDir.path)) ?? []).filter { $0.hasSuffix(".qpart") }
    }

    @Test func aSmallFileArrivesIntactAndIsMovedIntoTheSaveFolder() throws {
        let rig = try Rig(); defer { rig.close() }
        let r = rig.run("file", ["--size", "1000"])
        #expect(r.passed, "\(r.line)")
        #expect(r.line.contains("have=0 bytes=1000"), "\(r.line)")
        #expect(waitFor(5) { rig.saved.urls.count == 1 })
        let url = try #require(rig.saved.urls.first)
        #expect(url.lastPathComponent == "test.bin")
        #expect(try Data(contentsOf: url) == pattern(1000))
        #expect(leftovers(rig).isEmpty, "the .qpart must be gone after the move")
        #expect(rig.saved.failed == 0)
    }

    @Test func anEmptyFileArrives() throws {
        let rig = try Rig(); defer { rig.close() }
        let r = rig.run("file", ["--size", "0", "--name", "empty.txt"])
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(5) { rig.saved.urls.count == 1 })
        #expect(try Data(contentsOf: try #require(rig.saved.urls.first)).isEmpty)
    }

    @Test func aSixtyFourMegabyteFileArrivesByteForByte() throws {
        let rig = try Rig(); defer { rig.close() }
        let size = 64 * 1_048_576
        let r = rig.run("file", ["--size", "\(size)"])
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(10) { rig.saved.urls.count == 1 })
        let saved = try Data(contentsOf: try #require(rig.saved.urls.first))
        #expect(saved.count == size && saved == pattern(size))
        #expect(leftovers(rig).isEmpty)
    }

    @Test func aPartialLeftByAnEarlierAttemptIsResumedAtItsLastWholeBlock() throws {
        let rig = try Rig(); defer { rig.close() }
        let size = 8 * 1_048_576 + 13
        try FileManager.default.createDirectory(at: rig.qpartDir, withIntermediateDirectories: true)
        try pattern(3 * 1_048_576 + 524_288).write(to: rig.qpart("0a1b2c3d"))     // 3.5 MiB of the same pattern
        let r = rig.run("file", ["--size", "\(size)"])
        #expect(r.passed, "\(r.line)")
        #expect(r.line.contains("have=3145728"), "the Mac must ask for the rest from 3 MiB: \(r.line)")
        #expect(r.line.contains("bytes=\(size - 3 * 1_048_576)"), "\(r.line)")
        #expect(waitFor(10) { rig.saved.urls.count == 1 })
        let saved = try Data(contentsOf: try #require(rig.saved.urls.first))
        #expect(saved.count == size && saved == pattern(size), "the resumed file must equal the whole pattern")
    }

    @Test func aFileThatDoesNotFitIsRefusedSpaceAndLeavesNothingBehind() throws {
        let rig = try Rig(partial: .init(id: "A", free: 10 * 1_048_576)); defer { rig.close() }
        let r = rig.run("file", ["--size", "\(100 * 1_048_576)", "--expect", "space"])
        #expect(r.passed, "\(r.line)")
        #expect(leftovers(rig).isEmpty)
        #expect(rig.saved.urls.isEmpty)
    }

    @Test func aSaveFolderOnAnotherSmallVolumeRefusesAFileThatWouldNeedTheCopy() throws {
        let rig = try Rig(partial: .init(id: "A", free: .max / 2), destination: .init(id: "B", free: 50 * 1_048_576)); defer { rig.close() }
        let r = rig.run("file", ["--size", "\(10 * 1_048_576)", "--expect", "space"])
        // 10 MiB + 64 MiB margin do not fit in 50 MiB on the other volume.
        #expect(r.passed, "\(r.line)")
        #expect(rig.saved.urls.isEmpty)
    }

    @Test func aSaveFolderOnAnotherRoomyVolumeAccepts() throws {
        let rig = try Rig(partial: .init(id: "A", free: .max / 2), destination: .init(id: "B", free: .max / 2)); defer { rig.close() }
        let r = rig.run("file", ["--size", "\(2 * 1_048_576)"])
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(5) { rig.saved.urls.count == 1 })
    }

    @Test func anIdThatIsNotEightLowerCaseHexIsRefusedBadIdAndNothingIsCreated() throws {
        // One session serves one client (the token is single use), so every id gets its own server.
        for id in ["NOT-AN-ID", "ABCDEF01", "abc", "../../x"] {
            let rig = try Rig(); defer { rig.close() }
            let r = rig.run("file", ["--size", "100", "--id", id, "--expect", "bad-id"], limit: 20)
            #expect(r.passed, "\(id): \(r.line)")
            #expect(leftovers(rig).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("x.qpart").path))
            #expect(rig.saved.urls.isEmpty)
        }
    }

    @Test func aThirdFileAtOnceIsRefusedTooManyWhileTheFirstTwoFinish() throws {
        let rig = try Rig(); defer { rig.close() }
        let r = rig.run("file-many", [])
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(5) { rig.saved.urls.count == 2 })
        #expect(Set(rig.saved.urls.map(\.lastPathComponent)) == ["many-0.bin", "many-1.bin"])
    }

    @Test func aConnectionLostMidFileKeepsTheQpartFreesTheSlotAndTheNextAttemptResumes() throws {
        let size = 8 * 1_048_576 + 3
        let first = try Rig()
        let r = first.run("file-cut", ["--size", "\(size)"])
        #expect(r.passed, "\(r.line)")
        // The Mac notices the closed connection, gives the slot back and keeps the bytes it has.
        #expect(waitFor(10) { !first.inbox.hasActive }, "the slot of a lost transfer was never freed")
        let qpart = first.qpart("0a1b2c3d")
        let held = (try? FileManager.default.attributesOfItem(atPath: qpart.path)[.size] as? NSNumber)?.intValue ?? -1
        #expect(held > 0 && held < size, "a lost transfer must keep what arrived (found \(held) bytes)")
        #expect(first.saved.urls.isEmpty, "a lost transfer is not a saved file")
        first.close(keepingFiles: true)

        // A second attempt (a new session over the same folders) resumes at the last whole block.
        let second = try Rig(reusing: first)
        defer { second.close() }
        let again = second.run("file", ["--size", "\(size)"])
        #expect(again.passed, "\(again.line)")
        let expectedHave = held / 1_048_576 * 1_048_576
        #expect(again.line.contains("have=\(expectedHave) "), "expected a resume at \(expectedHave): \(again.line)")
        #expect(waitFor(10) { second.saved.urls.count == 1 })
        let saved = try Data(contentsOf: try #require(second.saved.urls.first))
        #expect(saved.count == size && saved == pattern(size), "the resumed file must equal the whole pattern")
    }

    @Test func aTransferInProgressIsNotIdleEvenWhenNoByteMovesForLongerThanTheIdleLimit() throws {
        // The session's idle limit is 2 s; the sender pauses for 5 s in the middle of the body (what a long copy to another disk looks like).
        var config = QuicSession.Config()
        config.idleMs = 2_000
        let rig = try Rig(config: config); defer { rig.close() }
        let r = rig.run("file-stall", ["--size", "\(1_048_576)", "--wait", "5"], limit: 40)
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(5) { rig.saved.urls.count == 1 })
        #expect(try Data(contentsOf: try #require(rig.saved.urls.first)) == pattern(1_048_576))
    }

    // MARK: the user cancels what is arriving (stage 2.9)

    @Test func cancellingAnArrivingFileAnswersCancelledKeepsThePartialAndASecondAttemptResumes() throws {
        let size = 9 * 1_048_576
        let first = try Rig()
        let progress = ReceiveBox()
        first.harness.server.onFileProgress = { progress.add($0) }
        first.harness.server.onFileEnded = { progress.end($0) }
        let server = first.harness.server
        // The sender stops after a third of the body; the Mac's Cancel comes while it is quiet.
        Thread.detachNewThread {
            // (The 3 MiB arrive within one report interval on localhost, so the reports cannot say when they are all here.)
            _ = waitFor(10) { !progress.seen.isEmpty }
            Thread.sleep(forTimeInterval: 1)
            server.cancelReceive()
        }
        let r = first.run("file-stall", ["--size", "\(size)", "--wait", "8", "--expect", "cancelled"], limit: 40)
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(5) { progress.ended.count == 1 })
        #expect(progress.seen.first?.done == 0 && progress.seen.allSatisfy { $0.size == Int64(size) && $0.name == "test.bin" })
        #expect(progress.ended == [progress.seen[0].key])
        #expect(waitFor(5) { !first.inbox.hasActive })
        let held = (try? FileManager.default.attributesOfItem(atPath: first.qpart("0a1b2c3d").path)[.size] as? NSNumber)?.intValue ?? -1
        #expect(held >= 2 * 1_048_576 && held < size, "a cancel keeps what arrived (found \(held))")
        #expect(first.saved.urls.isEmpty && first.saved.failed == 0, "neither saved nor an error")
        first.close(keepingFiles: true)

        let second = try Rig(reusing: first); defer { second.close() }
        let again = second.run("file", ["--size", "\(size)"])
        #expect(again.passed, "\(again.line)")
        #expect(again.line.contains("have=\(held / 1_048_576 * 1_048_576) "), "\(again.line)")
        #expect(waitFor(10) { second.saved.urls.count == 1 })
        #expect(try Data(contentsOf: try #require(second.saved.urls.first)) == pattern(size))
    }

    @Test func aCancelAfterTheLastByteDoesNotTakeTheFileBack() throws {
        let rig = try Rig(mover: { file, folder, header in
            Thread.sleep(forTimeInterval: 2)
            return try QuicFileInbox.systemMover(file, folder, header)
        })
        defer { rig.close() }
        let progress = ReceiveBox()
        rig.harness.server.onFileProgress = { progress.add($0) }
        rig.harness.server.onFileEnded = { progress.end($0) }
        let server = rig.harness.server
        Thread.detachNewThread {
            _ = waitFor(10) { progress.seen.last?.done == 4000 }
            server.cancelReceive()
        }
        let r = rig.run("file", ["--size", "4000"], limit: 40)
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(5) { rig.saved.urls.count == 1 && progress.ended.count == 1 })
    }

    @Test func theProgressOfAnArrivingFileIsAtMostFourReportsASecondAndEndsAtItsSize() throws {
        let rig = try Rig(); defer { rig.close() }
        let progress = ReceiveBox()
        rig.harness.server.onFileProgress = { progress.add($0) }
        rig.harness.server.onFileEnded = { progress.end($0) }
        let started = Date()
        let size = 64 * 1_048_576
        #expect(rig.run("file", ["--size", "\(size)"]).passed)
        let seconds = Date().timeIntervalSince(started)
        let done = progress.seen.map(\.done)
        #expect(done.first == 0 && done.last == Int64(size) && done == done.sorted())
        #expect(Double(done.count) <= seconds * 4 + 3, "\(done.count) reports in \(seconds) s")
        #expect(waitFor(5) { progress.ended.count == 1 })
    }

    @Test func aSlowMoveIntoTheSaveFolderDoesNotLetTheSessionGoIdle() throws {
        // The idle limit is 2 s and the move takes 6 s with not one byte on the connection (a copy to another disk): the session must live on and
        // the phone must still hear ok. Found on a device with a 2 GB file and an external disk: the session was ended during the copy.
        var config = QuicSession.Config()
        config.idleMs = 2_000
        let rig = try Rig(config: config, mover: { file, folder, header in
            Thread.sleep(forTimeInterval: 6)
            return try QuicFileInbox.systemMover(file, folder, header)
        })
        defer { rig.close() }
        let r = rig.run("file", ["--size", "4000"], limit: 40)
        #expect(r.passed, "\(r.line)")
        #expect(waitFor(5) { rig.saved.urls.count == 1 })
        #expect(try Data(contentsOf: try #require(rig.saved.urls.first)) == pattern(4000))
    }

    @Test func aBodyShorterThanTheHeaderIsAnsweredSizeAndTheQpartIsDeleted() throws {
        let rig = try Rig(); defer { rig.close() }
        let r = rig.run("file-short", [])
        #expect(r.passed, "\(r.line)")
        #expect(leftovers(rig).isEmpty)
        #expect(rig.saved.urls.isEmpty)
    }
}

// MARK: - files the Mac sends (stage 2.5)

/// The phone's side of a session the Mac asked for, played by the Rust client: it answers the Mac's `q.req` with `q.accept`, takes the offer,
/// connects and runs the `recv` scenario (the phone receiving one file). Everything on the Mac's side is real: `QuicServer`, the listener, the
/// Network.framework stream, `QuicFileSender`, `FileHandleSource` and `QuicFileRoute` (the blocking glue `FileSender` calls).
private final class PhoneSim: @unchecked Sendable {
    private let harness: Harness
    private let arguments: [String]
    private let lock = NSLock()
    private var _result: (passed: Bool, line: String)?
    private let finished = DispatchSemaphore(value: 0)

    init(_ harness: Harness, _ arguments: [String]) {
        self.harness = harness
        self.arguments = arguments
        Thread.detachNewThread { [self] in play() }
    }

    private func play() {
        var sid: String?
        _ = waitFor(10) {
            for case let .request(requested, kind, _) in harness.actions.all where kind == .file { sid = requested }
            return sid != nil
        }
        guard let sid else { return end((false, "the Mac never asked for a file session")) }
        harness.server.receive(.accept(sid: sid), onLan: true)
        var offer: QuicOffer?
        _ = waitFor(10) {
            for case let .offer(o) in harness.actions.all { offer = o }
            return offer != nil
        }
        guard let offer else { return end((false, "no offer")) }
        end(harness.run("recv", offer, extra: arguments, limit: 120))
    }

    private func end(_ result: (passed: Bool, line: String)) {
        lock.lock(); _result = result; lock.unlock()
        finished.signal()
    }

    func result(within seconds: Double = 120) -> (passed: Bool, line: String) {
        guard finished.wait(timeout: .now() + seconds) == .success else { return (false, "the simulated phone never finished") }
        lock.lock(); defer { lock.unlock() }
        return _result ?? (false, "no result")
    }
}

@Suite(.serialized, .enabled(if: echoClientURL != nil, "build the Rust client first: mac/scripts/quic-it.sh"), .timeLimit(.minutes(5)))
struct QuicFileSendIntegrationTests {
    private func patternFile(_ count: Int, in dir: URL, name: String = "test.bin") throws -> OutgoingItem {
        let url = dir.appendingPathComponent(name)
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count { bytes[i] = UInt8((i % 251 * 31 + 7) % 251) }
        }
        try data.write(to: url)
        return OutgoingItem(url: url, name: name, dir: nil, size: count, mtime: 1_700_000_000)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("l2m-qsend-it-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func send(_ h: Harness, _ item: OutgoingItem, onLan: Bool = true, isCancelled: @escaping @Sendable () -> Bool = { false },
                      progress: @escaping @Sendable (Int64) -> Void = { _ in }) -> QuicRouteResult {
        QuicFileRoute.send(server: h.server, onLan: onLan, item: item, id: FileSender.transferID(for: item),
                           mime: "application/octet-stream", progress: progress, isCancelled: isCancelled)
    }

    @Test func aSmallFileArrivesWholeAndTheSendEndsDelivered() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let item = try patternFile(1000, in: dir)
        let phone = PhoneSim(h, [])
        #expect(send(h, item) == .delivered)
        let seen = phone.result()
        #expect(seen.passed, "\(seen.line)")
        #expect(seen.line.contains("have=0 bytes=1000 size=1000"), "\(seen.line)")
    }

    @Test func aSixtyFourMegabyteFileArrivesByteForByteAndTheLastByteIsDelivered() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let size = 64 * 1_048_576
        let item = try patternFile(size, in: dir)
        let phone = PhoneSim(h, [])
        let reports = ProgressBox()
        #expect(send(h, item, progress: { reports.add($0) }) == .delivered)
        let seen = phone.result()
        #expect(seen.passed, "\(seen.line)")   // the Rust side compared every byte with the pattern
        #expect(seen.line.contains("bytes=\(size)"), "\(seen.line)")
        let progress = reports.all
        #expect(!progress.isEmpty && progress == progress.sorted(), "progress only grows")
        #expect(progress.last.map { $0 <= Int64(size) } == true)
    }

    @Test func aResumeSendsOnlyWhatThePhoneDoesNotHold() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let size = 8 * 1_048_576 + 13
        let item = try patternFile(size, in: dir)
        let phone = PhoneSim(h, ["--have", "\(3 * 1_048_576)"])
        #expect(send(h, item) == .delivered)
        let seen = phone.result()
        #expect(seen.passed, "\(seen.line)")   // the body it got equals pattern[have..]
        #expect(seen.line.contains("have=\(3 * 1_048_576) bytes=\(size - 3 * 1_048_576)"), "\(seen.line)")
    }

    @Test func thePhonesRefusalIsAnAnswerForTheUserNotALostConnection() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let item = try patternFile(5000, in: dir)
        let phone = PhoneSim(h, ["--expect", "space"])
        guard case let .failed(sentence, fatal) = send(h, item) else { Issue.record("expected a failure"); return }
        #expect(sentence.contains("out of space"), "\(sentence)")
        #expect(!fatal, "the phone is fine: the next file may work")
        #expect(phone.result().passed)
    }

    @Test func aPhoneThatCancelsInTheMiddleOfTheBodyIsCancelledNotALostLink() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let item = try patternFile(64 * 1_048_576, in: dir)
        let phone = PhoneSim(h, ["--refuse-at", "\(5 * 1_048_576)", "--expect", "cancelled"])
        #expect(send(h, item) == .cancelled, "linkLost would make the app send the file again by itself")
        let seen = phone.result()
        #expect(seen.passed, "\(seen.line)")
    }

    @Test func aPhoneWhoseDiskFailsInTheMiddleIsASentenceNotALostLink() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let item = try patternFile(64 * 1_048_576, in: dir)
        let phone = PhoneSim(h, ["--refuse-at", "\(5 * 1_048_576)", "--expect", "write"])
        guard case let .failed(sentence, fatal) = send(h, item) else { Issue.record("expected a failure"); return }
        #expect(sentence.contains("couldn't save it") && !fatal, "\(sentence)")
        #expect(phone.result().passed)
    }

    @Test func aCancelWhileThePhoneIsStillThinkingEndsCancelledAndTheStreamBreaks() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let item = try patternFile(2 * 1_048_576, in: dir)
        let phone = PhoneSim(h, ["--delay", "6", "--expect", "broken"])
        let flag = CancelFlag()
        // After 3.5 s: the example client looks at one stream at a time and spends 2 s on Network.framework's empty one first; a stream that is
        // reset before anyone read it never surfaces (the shipping client looks at each stream on its own).
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 3.5); flag.set() }
        let started = Date()
        #expect(send(h, item, isCancelled: { flag.value }) == .cancelled)
        #expect(Date().timeIntervalSince(started) < 5.5, "the cancel must not wait for the phone's answer")
        let seen = phone.result()
        #expect(seen.passed, "the phone must see the stream break: \(seen.line)")
    }

    /// Found on a device: `cancel()` alone ends the stream with a FIN, and the phone took the cancelled file for one that "arrived incomplete".
    @Test func aCancelInTheMiddleOfTheBodyLooksLikeABreakToThePhoneNotLikeAShortFile() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let item = try patternFile(32 * 1_048_576, in: dir)
        h.server.setFileRate(8_000_000)
        let phone = PhoneSim(h, ["--expect", "broken"])
        let moved = ProgressBox()
        #expect(send(h, item, isCancelled: { (moved.all.last ?? 0) > 2 * 1_048_576 }, progress: { moved.add($0) }) == .cancelled)
        let seen = phone.result()
        #expect(seen.passed, "\(seen.line)")
    }

    @Test func offTheLanThereIsNoSessionAndNothingIsSent() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let item = try patternFile(1000, in: dir)
        #expect(send(h, item, onLan: false) == .unavailable)
        #expect(h.actions.all.isEmpty, "nobody is asked over the relay")
    }

    @Test func aPhoneThatNeverAnswersMeansNoSessionAfterTheWait() throws {
        let h = try Harness(kinds: [.file]); defer { h.close() }
        let done = DispatchSemaphore(value: 0)
        let box = ProgressBox()
        h.server.ensureSession(onLan: true, timeoutMs: 400) { ok in box.add(ok ? 1 : 0); done.signal() }
        #expect(done.wait(timeout: .now() + 3) == .success)
        #expect(box.all == [0])
    }

    @Test func aKindTheBuildDoesNotServeIsNeverAsked() throws {
        let h = try Harness(kinds: [.echo]); defer { h.close() }
        let done = DispatchSemaphore(value: 0)
        let box = ProgressBox()
        h.server.ensureSession(onLan: true, timeoutMs: 5_000) { ok in box.add(ok ? 1 : 0); done.signal() }
        #expect(done.wait(timeout: .now() + 2) == .success, "refused at once, not after the timeout")
        #expect(box.all == [0])
        #expect(h.actions.all.isEmpty)
    }
}

private final class ReceiveBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [QuicFileProgress] = []
    private var ends: [UInt64] = []
    func add(_ p: QuicFileProgress) { lock.lock(); reports.append(p); lock.unlock() }
    func end(_ key: UInt64) { lock.lock(); ends.append(key); lock.unlock() }
    var seen: [QuicFileProgress] { lock.lock(); defer { lock.unlock() }; return reports }
    var ended: [UInt64] { lock.lock(); defer { lock.unlock() }; return ends }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int64] = []
    func add(_ value: Int64) { lock.lock(); items.append(value); lock.unlock() }
    var all: [Int64] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
