import Foundation
import Testing

/// One file continuing on the other path (plan stage 2.7): the REAL WebSocket `FileInbox` and the REAL `QuicFileInbox` on temporary folders,
/// joined the way `RelayClient.connectQuicInbox` joins them. The numbers come from `CrossResume` (pinned by the shared vectors); what is
/// checked here is that the files, the sets of stored chunks and the answers really follow them.
@MainActor @Suite struct CrossPathInboxTests {
    private let chunk = FileFrame.chunkRawBytes
    private let mib = 1_048_576

    private struct Rig {
        let root: URL
        let ws: FileInbox
        let quic: QuicFileInbox
        var wsDir: URL { root.appendingPathComponent("ws", isDirectory: true) }
        var qpartDir: URL { root.appendingPathComponent("quic", isDirectory: true) }
        func qpart(_ id: String) -> URL { qpartDir.appendingPathComponent("\(id).qpart") }
        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    private func rig(wsTTL: TimeInterval = 600, join: Bool = true) -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("l2m-cross-\(UUID().uuidString)", isDirectory: true)
        let save = root.appendingPathComponent("save", isDirectory: true)
        let quic = QuicFileInbox(directory: root.appendingPathComponent("quic", isDirectory: true), destination: { save })
        let ws = FileInbox(ttl: wsTTL, directory: root.appendingPathComponent("ws", isDirectory: true)) { _ in }
        if join {
            ws.quic = quic
            quic.setWSPartialClaim { id in DispatchQueue.main.sync { MainActor.assumeIsolated { ws.release(id, quietFor: 0) } } }
        }
        return Rig(root: root, ws: ws, quic: quic)
    }

    /// The whole file: `count` chunks, the last one `lastSize` bytes, each chunk's bytes a function of its number.
    private func whole(count: Int, lastSize: Int) -> Data {
        var data = Data()
        for seq in 0..<count { data.append(piece(seq, size: seq == count - 1 ? lastSize : chunk)) }
        return data
    }

    private func piece(_ seq: Int, size: Int) -> Data { Data((0..<size).map { UInt8(truncatingIfNeeded: seq &* 31 &+ $0) }) }

    private func frame(id: String, seq: Int, count: Int, lastSize: Int, name: String? = "f.bin") -> FileFrame.Parsed {
        let size = seq == count - 1 ? lastSize : chunk
        return FileFrame.parse(FileFrame.payload(mime: "x/y", bytes: piece(seq, size: size), name: name, dir: nil,
                                                 disp: FileFrame.dispSave, id: id, seq: seq, count: count))!
    }

    private func header(id: String, size: Int) -> QuicFileStream.Header {
        .init(dir: nil, id: id, mime: "application/octet-stream", mtime: 1_700_000_000, name: "f.bin", size: Int64(size))
    }

    private func offer(_ r: Rig, _ header: QuicFileStream.Header) async -> QuicFileInbox.OfferResult {
        await withCheckedContinuation { c in r.quic.offer(header) { c.resume(returning: $0) } }
    }

    private func plant(_ r: Rig, id: String, _ data: Data) throws {
        try FileManager.default.createDirectory(at: r.qpartDir, withIntermediateDirectories: true)
        try data.write(to: r.qpart(id))
    }

    // MARK: QUIC → WebSocket

    @Test func aQuicPartialIsContinuedByTheWebSocketPathAndEndsInTheSameFile() throws {
        let r = rig(); defer { r.cleanUp() }
        let count = 10, last = 1234
        let all = whole(count: count, lastSize: last)
        // QUIC wrote 4 MiB, then a torn 5 bytes of garbage at the end (the last block of an interrupted write), then the link went.
        try plant(r, id: "0a1b2c3d", all.prefix(4 * mib) + Data(repeating: 0xEE, count: 5))
        let covered = CrossResume.chunks(fromQuicLength: Int64(4 * mib + 5))
        #expect(covered == 6)                                            // 4 MiB = 6.4 chunks: 6 whole ones

        guard case let .buffered(_, _, have) = r.ws.accept(frame(id: "0a1b2c3d", seq: 9, count: count, lastSize: last)) else { Issue.record("not buffered"); return }
        #expect(have == covered, "the first ack tells the sender where to go on")

        for seq in covered..<(count - 1) {
            let result = r.ws.accept(frame(id: "0a1b2c3d", seq: seq, count: count, lastSize: last))
            if seq < count - 2 { guard case .buffered = result else { Issue.record("not buffered at \(seq)"); return } }
            else {
                guard case let .done(file) = result, case let .file(url) = file.payload else { Issue.record("not done"); return }
                #expect(url == r.qpart("0a1b2c3d"), "the transfer ends in the QUIC partial's own file: no copy")
                #expect(try Data(contentsOf: url) == all, "every byte, the QUIC part and the WebSocket part, in place, and not the torn garbage")
            }
        }
        #expect(r.ws.progress == nil)
    }

    @Test func theLastChunkAlwaysComesOverTheWireEvenWhenTheQuicPartialIsLongerThanTheFile() throws {
        let r = rig(); defer { r.cleanUp() }
        let count = 20, last = 700
        try plant(r, id: "11111111", Data(count: 13 * mib))                // 13 MiB = 20.8 chunks, more than the 20 the file has
        guard case let .buffered(_, total, have) = r.ws.accept(frame(id: "11111111", seq: 0, count: count, lastSize: last)) else { Issue.record("not buffered"); return }
        #expect(total == count)
        #expect(have == count - 1, "everything but the last chunk counts as stored: the last one is what completes the file")
    }

    @Test func aQuicPartialKeepsItsFileWhenTheWebSocketSideLetsGoOrGivesUp() async throws {
        let r = rig(wsTTL: 0.01); defer { r.cleanUp() }
        try plant(r, id: "22222222", whole(count: 8, lastSize: 100).prefix(3 * mib))
        _ = r.ws.accept(frame(id: "22222222", seq: 7, count: 8, lastSize: 100))
        try await Task.sleep(for: .milliseconds(60))
        r.ws.sweep()                                                     // the WebSocket TTL passed: a temp file would be deleted now
        #expect(FileManager.default.fileExists(atPath: r.qpart("22222222").path), "the six-hour rule is QUIC's, not the WebSocket TTL")
        #expect(r.ws.progress == nil)
    }

    @Test func aWebSocketTransferOfAnIdQuicIsReceivingRightNowDoesNotTouchItsFile() async throws {
        let r = rig(); defer { r.cleanUp() }
        let size = 8 * mib
        guard case .accepted = await offer(r, header(id: "33333333", size: size)) else { Issue.record("offer refused"); return }
        #expect(r.quic.isActive("33333333"))
        guard case let .buffered(_, _, have) = r.ws.accept(frame(id: "33333333", seq: 0, count: 13, lastSize: 100)) else { Issue.record("not buffered"); return }
        #expect(have == 1, "a fresh temp file of its own: the QUIC transfer is not disturbed")
        #expect(try FileManager.default.attributesOfItem(atPath: r.qpart("33333333").path)[.size] as? Int == 0)
    }

    @Test func anIdThatIsNotEightHexDigitsIsNeverLookedUpInTheQuicFolder() throws {
        let r = rig(); defer { r.cleanUp() }
        try FileManager.default.createDirectory(at: r.qpartDir, withIntermediateDirectories: true)
        let sneaky = r.qpartDir.appendingPathComponent("x.qpart")
        try Data(repeating: 9, count: 5).write(to: sneaky)
        for id in ["x", "../quic/x", "ABCDEF12", "1234567"] {
            guard case .buffered = r.ws.accept(frame(id: id, seq: 0, count: 3, lastSize: 10)) else { continue }
        }
        #expect(try Data(contentsOf: sneaky) == Data(repeating: 9, count: 5), "never opened, never cut")
    }

    // MARK: WebSocket → QUIC

    @Test func aQuicOfferTakesOverAWebSocketPartialOfTheSameId() async throws {
        let r = rig(); defer { r.cleanUp() }
        let count = 10, last = 321
        let all = whole(count: count, lastSize: last)
        for seq in 0..<4 { _ = r.ws.accept(frame(id: "0a1b2c3d", seq: seq, count: count, lastSize: last)) }   // 4 chunks over the WebSocket
        let wsTemp = try FileManager.default.contentsOfDirectory(atPath: r.wsDir.path)
        #expect(wsTemp.count == 1)

        guard case let .accepted(have, _) = await offer(r, header(id: "0a1b2c3d", size: all.count)) else { Issue.record("offer refused"); return }
        #expect(have == CrossResume.quicHave(fromChunks: 4), "4 chunks = 2 560 KiB, the QUIC receiver rounds down to 2 MiB")
        #expect(have == Int64(2 * mib))
        let taken = try Data(contentsOf: r.qpart("0a1b2c3d"))
        #expect(taken == all.prefix(2 * mib), "the prefix is byte for byte what the WebSocket path had stored")
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.wsDir.path).isEmpty, "the WebSocket temp file became the .qpart")
        #expect(r.ws.progress == nil, "and the WebSocket inbox forgot the transfer")
    }

    @Test func aWebSocketTransferThatIsBeingWrittenRightNowIsNotTakenOver() async throws {
        let r = rig(); defer { r.cleanUp() }
        // the claim of this rig lets a partial go at once (quietFor 0); a real one waits 3 s of quiet: use the real default here
        r.quic.setWSPartialClaim { id in DispatchQueue.main.sync { MainActor.assumeIsolated { r.ws.release(id) } } }
        for seq in 0..<2 { _ = r.ws.accept(frame(id: "44444444", seq: seq, count: 10, lastSize: 10)) }
        #expect(await offer(r, header(id: "44444444", size: 10 * chunk)) == .refused(.busy))
        #expect(!FileManager.default.fileExists(atPath: r.qpart("44444444").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.wsDir.path).count == 1, "the WebSocket transfer is untouched")
    }

    @Test func anExistingQpartWinsAndTheWebSocketTempFileIsDropped() async throws {
        let r = rig(join: false); defer { r.cleanUp() }
        let all = whole(count: 10, lastSize: 50)
        // The WebSocket partial came first (a temp file of its own) ...
        for seq in 0..<2 { _ = r.ws.accept(frame(id: "55555555", seq: seq, count: 10, lastSize: 50)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.wsDir.path).count == 1)
        // ... then a QUIC partial of the same id appeared (the other path got further), and the two inboxes were joined.
        try plant(r, id: "55555555", all.prefix(3 * mib))
        let ws = r.ws
        r.quic.setWSPartialClaim { id in DispatchQueue.main.sync { MainActor.assumeIsolated { ws.release(id, quietFor: 0) } } }
        guard case let .accepted(have, _) = await offer(r, header(id: "55555555", size: all.count)) else { Issue.record("offer refused"); return }
        #expect(have == Int64(3 * mib), "the .qpart that is already there is the one that is used")
        #expect(try Data(contentsOf: r.qpart("55555555")) == all.prefix(3 * mib))
        #expect(try FileManager.default.contentsOfDirectory(atPath: r.wsDir.path).isEmpty, "the WebSocket temp file is dropped, not left to rot")
    }

    @Test func withoutAWebSocketPartialAnOfferBehavesAsBefore() async throws {
        let r = rig(); defer { r.cleanUp() }
        guard case let .accepted(have, _) = await offer(r, header(id: "66666666", size: 5 * mib)) else { Issue.record("offer refused"); return }
        #expect(have == 0)
    }

    // MARK: release

    @Test func releaseGivesAQuietPartialAwayAndKeepsAQuicBackedFile() throws {
        let r = rig(); defer { r.cleanUp() }
        _ = r.ws.accept(frame(id: "77777777", seq: 0, count: 5, lastSize: 10))
        _ = r.ws.accept(frame(id: "77777777", seq: 1, count: 5, lastSize: 10))
        #expect(r.ws.release("77777777") == .busy, "written a moment ago")
        guard case let .released(url, chunks) = r.ws.release("77777777", quietFor: 0) else { Issue.record("not released"); return }
        #expect(chunks == 2)
        #expect(FileManager.default.fileExists(atPath: url.path), "the file is the caller's now")
        #expect(r.ws.release("77777777", quietFor: 0) == .none, "gone from the WebSocket inbox")

        try plant(r, id: "88888888", whole(count: 6, lastSize: 5).prefix(2 * mib))
        _ = r.ws.accept(frame(id: "88888888", seq: 5, count: 6, lastSize: 5))
        #expect(r.ws.release("88888888", quietFor: 0) == .none, "a partial that already lives in a .qpart is just let go")
        #expect(FileManager.default.fileExists(atPath: r.qpart("88888888").path))
    }

    @Test func clearingAnIncompleteFileWaitsForTheWebSocketPathToLetGoOfIt() async throws {
        let r = rig(); defer { r.cleanUp() }
        try plant(r, id: "99999999", whole(count: 6, lastSize: 5).prefix(2 * mib))
        _ = r.ws.accept(frame(id: "99999999", seq: 4, count: 6, lastSize: 5))
        #expect(r.ws.activeQuicIds() == ["99999999"] && r.ws.activeQuicIds(quietFor: 0).isEmpty, "arriving, so not incomplete")
        #expect(!r.ws.letGoOfQuicPartial("99999999"), "a chunk came a moment ago: not deletable")
        _ = r.ws.accept(frame(id: "aaaa0000", seq: 0, count: 5, lastSize: 10))
        #expect(r.ws.activeQuicIds() == ["99999999"], "a partial of the WebSocket path's own is not a QUIC one")
        #expect(r.ws.letGoOfQuicPartial("aaaa0000") && r.ws.release("aaaa0000") == .busy, "and it is not let go by this")
        #expect(r.ws.letGoOfQuicPartial("bbbb0000"), "nothing to let go of")
    }
}
