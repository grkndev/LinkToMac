import Foundation
import Testing

/// A stand-in for the phone: records every frame the sender emits and answers per `behavior`.
private final class FakePhone: @unchecked Sendable {
    enum Behavior {
        case acks                  // ack every chunk immediately
        case silent                // never answer
        case nack(onSeq: Int, String)
        case noLink                // no transport available
        case acksWithHave(Int)     // ack every chunk, reporting `have` (resume)
    }

    private let lock = NSLock()
    private var _frames: [FileFrame.Parsed] = []
    var behavior: Behavior
    /// Per-frame latency, so a test can still be mid-batch when it queues more work.
    var delay: TimeInterval = 0
    weak var sender: FileSender?

    init(_ behavior: Behavior) { self.behavior = behavior }

    var frames: [FileFrame.Parsed] { lock.lock(); defer { lock.unlock() }; return _frames }

    lazy var transport: FileSender.Transport = { [unowned self] payload in
        guard let frame = FileFrame.parse(payload) else { return nil }
        lock.lock(); _frames.append(frame); lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        switch behavior {
        case .acks:
            if let id = frame.id { sender?.ack(id: id, seq: frame.seq) }
        case let .acksWithHave(have):
            if let id = frame.id { sender?.ack(id: id, seq: frame.seq, have: have) }
        case .silent:
            break
        case let .nack(seq, reason):
            if let id = frame.id {
                if frame.seq == seq { sender?.nack(id: id, reason: reason) } else { sender?.ack(id: id, seq: frame.seq) }
            }
        case .noLink:
            return nil
        }
        return .lan
    }
}

private func config(timeout: TimeInterval = 0.4) -> FileSender.Config {
    var c = FileSender.Config()
    c.chunkBytes = 4
    c.ackTimeout = timeout
    c.relayChunkInterval = 0
    c.linkSettleTimeout = 0.3
    c.linkSettleInterval = 0.02
    return c
}

private func makeFile(_ bytes: Int, name: String = "f.bin", in dir: URL) throws -> OutgoingItem {
    let url = dir.appendingPathComponent(name)
    try Data((0..<bytes).map { UInt8($0 % 251) }).write(to: url)
    return OutgoingItem(url: url, name: name, dir: nil, size: bytes)
}

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("l2m-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func run(_ sender: FileSender, _ items: [OutgoingItem], _ phone: FakePhone) async -> BatchResult {
    phone.sender = sender
    return await withCheckedContinuation { cont in
        sender.send(items: items, transport: phone.transport, progress: { _ in }, done: { cont.resume(returning: $0) })
    }
}

@Suite struct FileSenderTests {
    @Test func smallFileIsAckedAndReportedSent() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(3, in: dir) // under one chunk
        let phone = FakePhone(.acks)
        let result = await run(FileSender(config: config()), [item], phone)

        #expect(result.sent == ["f.bin"])
        #expect(result.failures.isEmpty)
        #expect(phone.frames.count == 1)
        #expect(phone.frames[0].id != nil) // the id is what makes the phone ack at all
        #expect(phone.frames[0].disp == FileFrame.dispSave)
    }

    @Test func chunksArriveInOrderAndReassemble() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir) // 4 + 4 + 2
        let phone = FakePhone(.acks)
        let result = await run(FileSender(config: config()), [item], phone)

        #expect(result.sent.count == 1)
        #expect(phone.frames.map(\.seq) == [0, 1, 2])
        #expect(phone.frames.allSatisfy { $0.count == 3 })
        let rebuilt = phone.frames.reduce(Data()) { $0 + $1.bytes }
        #expect(rebuilt == (try Data(contentsOf: item.url)))
    }

    @Test func folderPathRidesOnEveryChunk() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        var item = try makeFile(9, in: dir)
        item = OutgoingItem(url: item.url, name: item.name, dir: "Album/Sub", size: item.size)
        let phone = FakePhone(.acks)
        _ = await run(FileSender(config: config()), [item], phone)
        #expect(phone.frames.allSatisfy { $0.dir == "Album/Sub" })
    }

    @Test func silentPhoneTimesOutAndTheNextSendDoesNotCrash() async throws {
        // The crash, end to end: a transfer that ends short of its acks, then another.
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(3, in: dir)
        let sender = FileSender(config: config(timeout: 0.1))

        let first = await run(sender, [item], FakePhone(.silent))
        #expect(first.sent.isEmpty)
        #expect(first.failures.first?.reason == "Your phone stopped responding")

        let second = await run(sender, [item], FakePhone(.acks))
        #expect(second.sent == ["f.bin"])
    }

    @Test func nackFailsFastWithThePhonesReasonAndTheBatchContinues() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makeFile(12, name: "a.bin", in: dir)
        let b = try makeFile(3, name: "b.bin", in: dir)
        let phone = FakePhone(.nack(onSeq: 1, "Storage full"))
        let started = Date()
        let result = await run(FileSender(config: config(timeout: 5)), [a, b], phone)

        #expect(Date().timeIntervalSince(started) < 3) // did not sit out the 5 s timeout
        #expect(result.failures == [.init(name: "a.bin", reason: "Storage full")])
        // b has a single chunk (seq 0), which the fake acks, so a refused file is not fatal.
        #expect(result.sent == ["b.bin"])
    }

    @Test func lostLinkEndsTheBatchAtOnce() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let items = [try makeFile(3, name: "a", in: dir), try makeFile(3, name: "b", in: dir)]
        let started = Date()
        let result = await run(FileSender(config: config(timeout: 5)), items, FakePhone(.noLink))

        #expect(Date().timeIntervalSince(started) < 3)
        #expect(result.failures.count == 1)
        #expect(result.failures.first?.reason == "Lost the connection to your phone")
        #expect(result.notSent == 1) // b was never attempted: the link is gone for it too
    }

    @Test func filesInABatchGoOneAfterAnother() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let items = [try makeFile(5, name: "a", in: dir), try makeFile(5, name: "b", in: dir), try makeFile(5, name: "c", in: dir)]
        let phone = FakePhone(.acks)
        let result = await run(FileSender(config: config()), items, phone)

        #expect(result.sent == ["a", "b", "c"])
        #expect(phone.frames.compactMap(\.name) == ["a", "a", "b", "b", "c", "c"])
    }

    @Test func aDropMidBatchJoinsIt() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let first = try makeFile(40, name: "first", in: dir)
        let late = try makeFile(3, name: "late", in: dir)
        let sender = FileSender(config: config())
        let phone = FakePhone(.acks)
        phone.delay = 0.01 // 10 chunks ≈ 100 ms: ample time for the second send to land mid-batch
        phone.sender = sender

        let result: BatchResult = await withCheckedContinuation { cont in
            sender.send(items: [first], transport: phone.transport, progress: { _ in },
                        done: { cont.resume(returning: $0) })
            sender.send(items: [late], transport: phone.transport, progress: { _ in }, done: { _ in
                Issue.record("a joined drop must not start its own batch")
            })
        }
        #expect(result.sent == ["first", "late"])
    }

    @Test func cancelStopsTheBatch() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let items = [try makeFile(40, name: "a", in: dir), try makeFile(40, name: "b", in: dir)]
        let sender = FileSender(config: config(timeout: 5))
        let phone = FakePhone(.silent)
        phone.sender = sender

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { sender.cancel() }
        let started = Date()
        let result: BatchResult = await withCheckedContinuation { cont in
            sender.send(items: items, transport: phone.transport, progress: { _ in }, done: { cont.resume(returning: $0) })
        }
        #expect(Date().timeIntervalSince(started) < 3)
        #expect(result.cancelled)
        #expect(result.sent.isEmpty)
        #expect(result.failures.isEmpty) // cancelling is not a failure
        #expect(!sender.isBusy)
    }

    @Test func progressTracksBytesAcrossTheBatch() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let items = [try makeFile(8, name: "a", in: dir), try makeFile(8, name: "b", in: dir)]
        let sender = FileSender(config: config())
        let phone = FakePhone(.acks)
        phone.sender = sender
        let seen = Locked<[BatchProgress]>([])

        _ = await withCheckedContinuation { (cont: CheckedContinuation<BatchResult, Never>) in
            sender.send(items: items, transport: phone.transport,
                        progress: { p in seen.mutate { $0.append(p) } }, done: { cont.resume(returning: $0) })
        }
        let all = seen.value
        #expect(all.last?.overallFraction == 1 || all.last?.doneBytes == 16)
        #expect(all.allSatisfy { $0.totalBytes == 16 && $0.count == 2 })
        // The bar only ever moves forward.
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.doneBytes <= $1.doneBytes })
        #expect(all.contains { $0.index == 2 })
    }

    /// Polls `condition` for up to `seconds`; the sender runs on its own queue, so a test waits for it.
    private func waitUntil(_ seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    @Test func theBarMovesWithThePhonesAcknowledgementsNotWithTheHandOff() async throws {
        // Handing a chunk to the transport only QUEUES it behind the upload, which on a slow uplink
        // takes seconds; the bar used to read 100% the moment the last chunk was queued, then sat
        // there while the phone had not received a byte.
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(12, in: dir)                 // 3 chunks of 4 bytes; the window (4) holds them all
        let sender = FileSender(config: config(timeout: 10))
        let phone = FakePhone(.silent)                       // takes every chunk and says nothing
        phone.sender = sender
        let seen = Locked<[BatchProgress]>([])
        let result = Locked<BatchResult?>(nil)
        sender.send(items: [item], transport: phone.transport,
                    progress: { p in seen.mutate { $0.append(p) } }, done: { r in result.mutate { $0 = r } })

        // All three chunks are handed over…
        #expect(await waitUntil { phone.frames.count == 3 })
        let id = try #require(phone.frames.first?.id)
        // …and the bar has not moved: nothing was acknowledged.
        #expect(seen.value.allSatisfy { $0.currentDone == 0 }, "queued is not delivered: \(seen.value.map(\.currentDone))")

        sender.ack(id: id, seq: 0)
        #expect(await waitUntil { seen.value.last?.currentDone == 4 })
        sender.ack(id: id, seq: 1)
        #expect(await waitUntil { seen.value.last?.currentDone == 8 })
        #expect(result.value == nil, "still waiting for the last chunk")

        sender.ack(id: id, seq: 2)
        #expect(await waitUntil { result.value != nil })
        #expect(result.value?.sent == ["f.bin"])
        #expect(seen.value.last?.currentDone == 12)
        #expect(zip(seen.value, seen.value.dropFirst()).allSatisfy { $0.currentDone <= $1.currentDone })
    }

    @Test func aShortFinalChunkIsCountedAtItsRealSize() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)                 // chunks of 4, 4, 2
        let sender = FileSender(config: config(timeout: 10))
        let phone = FakePhone(.silent)
        phone.sender = sender
        let seen = Locked<[BatchProgress]>([])
        sender.send(items: [item], transport: phone.transport,
                    progress: { p in seen.mutate { $0.append(p) } }, done: { _ in })
        #expect(await waitUntil { phone.frames.count == 3 })
        let id = try #require(phone.frames.first?.id)
        for seq in 0..<3 { sender.ack(id: id, seq: seq) }
        #expect(await waitUntil { seen.value.last?.currentDone == 10 }, "10 bytes, not 12: \(seen.value.map(\.currentDone))")
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); body(&stored); lock.unlock() }
}

@Suite struct FileSenderResumeTests {
    @Test func theAcksHaveSkipsTheChunksThePhoneAlreadyHolds() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(40, in: dir) // 10 chunks of 4 bytes
        let phone = FakePhone(.acksWithHave(6))
        let result = await run(FileSender(config: config()), [item], phone)

        #expect(result.sent == ["f.bin"])
        // Chunk 0 goes out, its ack says "I have 0..<6", so the sender jumps straight to chunk 6.
        #expect(phone.frames.map(\.seq) == [0, 6, 7, 8, 9])
        let tail = phone.frames.dropFirst().reduce(Data()) { $0 + $1.bytes }
        #expect(tail == (try Data(contentsOf: item.url)).suffix(16))
    }

    @Test func aHaveBeyondTheEndStillSendsTheLastChunk() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(40, in: dir)
        let phone = FakePhone(.acksWithHave(9999))
        let result = await run(FileSender(config: config()), [item], phone)

        #expect(result.sent == ["f.bin"])
        // Clamped: the last chunk must still go, because it is what completes the file.
        #expect(phone.frames.map(\.seq) == [0, 9])
    }

    @Test func resumeProgressCountsSkippedBytesAsDone() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(40, in: dir)
        let sender = FileSender(config: config())
        let phone = FakePhone(.acksWithHave(6))
        phone.sender = sender
        let seen = Locked<[BatchProgress]>([])
        _ = await withCheckedContinuation { (cont: CheckedContinuation<BatchResult, Never>) in
            sender.send(items: [item], transport: phone.transport,
                        progress: { p in seen.mutate { $0.append(p) } }, done: { cont.resume(returning: $0) })
        }
        let all = seen.value
        #expect(all.contains { $0.currentDone == 24 }) // 6 chunks × 4 bytes jumped over
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.currentDone <= $1.currentDone })
        #expect(all.last?.currentDone == 40)
    }

    @Test func theTransferIDIsStableForTheSameFileAndChangesWhenItIsEdited() {
        let url = URL(fileURLWithPath: "/tmp/a.bin")
        let base = OutgoingItem(url: url, name: "a.bin", dir: "Trip", size: 100, mtime: 1_000)
        let again = OutgoingItem(url: URL(fileURLWithPath: "/elsewhere/a.bin"), name: "a.bin", dir: "Trip", size: 100, mtime: 1_000)
        #expect(FileSender.transferID(for: base) == FileSender.transferID(for: again)) // same file, same id
        #expect(FileSender.transferID(for: base).count == 8)
        #expect(FileSender.transferID(for: base) != FileSender.transferID(for: OutgoingItem(url: url, name: "a.bin", dir: "Trip", size: 101, mtime: 1_000)))
        #expect(FileSender.transferID(for: base) != FileSender.transferID(for: OutgoingItem(url: url, name: "a.bin", dir: "Trip", size: 100, mtime: 1_001)))
        #expect(FileSender.transferID(for: base) != FileSender.transferID(for: OutgoingItem(url: url, name: "a.bin", dir: nil, size: 100, mtime: 1_000)))
    }
}

@Suite struct BatchProgressTests {
    @Test func labelNamesTheFileWithItsOwnPercent() {
        let p = BatchProgress(currentName: "rapor.pdf", currentDone: 50, currentTotal: 100, index: 2, count: 5,
                              doneBytes: 150, totalBytes: 1000)
        #expect(p.label == "rapor.pdf (50%)")
        #expect(p.overallFraction == 0.15)
    }

    @Test func emptyTotalsDoNotDivideByZero() {
        let p = BatchProgress.starting(name: "x")
        #expect(p.overallFraction == 0)
        #expect(p.label == "x (0%)")
    }
}

// MARK: - the QUIC route (stage 2.5)

private final class RouteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(name: String, id: String)] = []
    private var _progress: [BatchProgress] = []
    var calls: [(name: String, id: String)] { lock.lock(); defer { lock.unlock() }; return _calls }
    var progress: [BatchProgress] { lock.lock(); defer { lock.unlock() }; return _progress }
    func add(call: (String, String)) { lock.lock(); _calls.append(call); lock.unlock() }
    func add(progress p: BatchProgress) { lock.lock(); _progress.append(p); lock.unlock() }
}

private func runRouted(_ sender: FileSender, _ items: [OutgoingItem], _ phone: FakePhone, log: RouteLog = RouteLog(),
                       choose: @escaping @Sendable (Int) -> FileTransportChoice,
                       quic: @escaping QuicRoute) async -> BatchResult {
    phone.sender = sender
    return await withCheckedContinuation { cont in
        sender.send(items: items, transport: phone.transport, choose: choose, quic: quic,
                    progress: { log.add(progress: $0) }, done: { cont.resume(returning: $0) })
    }
}

@Suite struct FileSenderQuicRouteTests {
    @Test func aFileTheRuleSendsOverQuicNeverTouchesTheWebSocketPath() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)
        let phone = FakePhone(.acks)
        let log = RouteLog()
        let result = await runRouted(FileSender(config: config()), [item], phone, log: log, choose: { _ in .quic }, quic: { item, id, _, progress, _ in
            log.add(call: (item.name, id))
            progress(Int64(item.size))
            return .delivered
        })
        #expect(result.sent == ["f.bin"])
        #expect(phone.frames.isEmpty, "no chunk went over the WebSocket")
        #expect(log.calls.count == 1)
        #expect(log.calls[0].id == FileSender.transferID(for: item), "the same deterministic id as the WebSocket path, which is what makes a resume possible")
    }

    @Test func theBarNeverReadsFullBeforeThePhonesReceipt() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)
        let log = RouteLog()
        _ = await runRouted(FileSender(config: config()), [item], FakePhone(.acks), log: log, choose: { _ in .quic }, quic: { item, _, _, progress, _ in
            progress(Int64(item.size))        // every byte handed to the stack
            progress(Int64(item.size) + 99)   // and then some nonsense
            return .delivered
        })
        let beforeTheEnd = log.progress.dropLast()   // the last report is the receipt
        #expect(beforeTheEnd.allSatisfy { $0.currentDone < item.size }, "taken by the stack is not delivered")
        #expect(log.progress.last?.currentDone == item.size)
    }

    @Test func withoutASessionASmallFileStillGoesTheWebSocketWay() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)
        let phone = FakePhone(.acks)
        let result = await runRouted(FileSender(config: config()), [item], phone, choose: { _ in .quic }, quic: { _, _, _, _, _ in .unavailable })
        #expect(result.sent == ["f.bin"])
        #expect(phone.frames.count == 3, "4 + 4 + 2 bytes went as chunks")
    }

    @Test func withoutASessionAFileTooBigForTheWebSocketSaysItNeedsTheLan() async throws {
        let big = OutgoingItem(url: URL(fileURLWithPath: "/nonexistent/big.bin"), name: "big.bin", dir: nil, size: FileFrame.maxTransferBytes + 1)
        let phone = FakePhone(.acks)
        let result = await runRouted(FileSender(config: config()), [big], phone, choose: { _ in .quic }, quic: { _, _, _, _, _ in .unavailable })
        #expect(result.sent.isEmpty)
        #expect(result.failures.first?.reason.contains("same Wi-Fi") == true)
        #expect(phone.frames.isEmpty)
    }

    @Test func aBigFileWithoutALanWaitsAndTheNextFilesGoOn() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let big = OutgoingItem(url: URL(fileURLWithPath: "/nonexistent/big.bin"), name: "big.bin", dir: "Trip", size: FileFrame.maxTransferBytes + 1)
        let small = try makeFile(10, in: dir)
        let log = RouteLog()
        let result = await runRouted(FileSender(config: config()), [big, small], FakePhone(.acks), log: log,
                                     choose: { $0 > FileFrame.maxTransferBytes ? .waitForLan : .ws }, quic: { _, _, _, _, _ in .delivered })
        #expect(result.waiting == [big])
        #expect(result.sent == ["f.bin"])
        #expect(result.failures.isEmpty)
        #expect(result.notSent == 0)
        #expect(log.progress.last?.waitingLabel == "1 waiting for Wi-Fi")
    }

    @Test func withoutASessionABigFileWaitsWhenTheLinkTurnsOutToBeGone() async throws {
        let big = OutgoingItem(url: URL(fileURLWithPath: "/nonexistent/big.bin"), name: "big.bin", dir: nil, size: FileFrame.maxTransferBytes + 1)
        let asked = LockedCounter()
        let result = await runRouted(FileSender(config: config()), [big], FakePhone(.acks),
                                     choose: { _ in asked.next() == 0 ? .quic : .waitForLan }, quic: { _, _, _, _, _ in .unavailable })
        #expect(result.waiting == [big])
        #expect(result.failures.isEmpty)
    }

    @Test func tooLargeIsASentenceNotAnAttempt() async throws {
        let big = OutgoingItem(url: URL(fileURLWithPath: "/nonexistent/big.bin"), name: "big.bin", dir: nil, size: FileFrame.maxTransferBytes + 1)
        for verdict in [FileTransportChoice.tooLarge] {
            let log = RouteLog()
            let result = await runRouted(FileSender(config: config()), [big], FakePhone(.acks), log: log, choose: { _ in verdict }, quic: { _, _, _, _, _ in
                log.add(call: ("x", "x")); return .delivered
            })
            #expect(result.failures.count == 1)
            #expect(log.calls.isEmpty, "the QUIC route is not even tried")
        }
    }

    @Test func aFailureThatIsNotFatalLetsTheNextFileGo() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makeFile(10, name: "a.bin", in: dir), b = try makeFile(10, name: "b.bin", in: dir)
        let result = await runRouted(FileSender(config: config()), [a, b], FakePhone(.acks), choose: { _ in .quic }, quic: { item, _, _, _, _ in
            item.name == "a.bin" ? .failed("a.bin: your phone is out of space", fatal: false) : .delivered
        })
        #expect(result.sent == ["b.bin"])
        #expect(result.failures.map(\.name) == ["a.bin"])
    }

    @Test func aFatalFailureStopsTheBatch() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makeFile(10, name: "a.bin", in: dir), b = try makeFile(10, name: "b.bin", in: dir)
        let result = await runRouted(FileSender(config: config()), [a, b], FakePhone(.acks), choose: { _ in .quic }, quic: { _, _, _, _, _ in
            .failed("Lost the connection to your phone", fatal: true)
        })
        #expect(result.sent.isEmpty)
        #expect(result.notSent == 1, "the second file was never tried")
    }

    @Test func theRuleIsAskedAgainForEveryFileSoALinkChangeBetweenFilesIsHonoured() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makeFile(10, name: "a.bin", in: dir), b = try makeFile(10, name: "b.bin", in: dir)
        let asked = LockedCounter()
        let phone = FakePhone(.acks)
        let result = await runRouted(FileSender(config: config()), [a, b], phone, choose: { _ in asked.next() == 0 ? .quic : .ws }, quic: { _, _, _, _, _ in .delivered })
        #expect(result.sent == ["a.bin", "b.bin"])
        #expect(phone.frames.allSatisfy { $0.name == "b.bin" } && !phone.frames.isEmpty, "the second file took the WebSocket path")
    }

    @Test func aCancelOnThePhoneStopsTheWholeBatchAndIsNotAFailure() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makeFile(10, name: "a.bin", in: dir), b = try makeFile(10, name: "b.bin", in: dir), c = try makeFile(10, name: "c.bin", in: dir)
        let asked = LockedCounter()
        let result = await runRouted(FileSender(config: config()), [a, b, c], FakePhone(.acks), choose: { _ in .quic },
                                     quic: { _, _, _, _, _ in asked.next() == 0 ? .delivered : .cancelled })   // nobody cancelled on this side
        #expect(result.cancelled)
        #expect(result.sent == ["a.bin"])
        #expect(result.failures.isEmpty, "a cancel is not a failure")
        #expect(result.notSent == 1 && asked.next() == 2, "the third file was never tried")
        let rows = FileHistoryBuilder.sentRecords(items: [a, b, c], result: result)
        #expect(rows.filter { $0.status == .failed("Cancelled") }.count == 2, "\(rows.map(\.status))")
    }

    @Test func aCancelIsSeenByTheRouteThroughItsFlagAndEndsTheFileAsCancelled() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)
        let sender = FileSender(config: config())
        let result = await runRouted(sender, [item], FakePhone(.acks), choose: { _ in .quic }, quic: { _, _, _, _, isCancelled in
            sender.cancel()
            return isCancelled() ? .cancelled : .delivered
        })
        #expect(result.cancelled)
        #expect(result.sent.isEmpty)
    }

    // MARK: a stream that breaks part way (stage 2.7)

    @Test func aStreamThatBreaksMidFileContinuesOverTheWebSocketPathWhenTheLinkIsOnTheRelayNow() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)
        let phone = FakePhone(.acks)
        let asked = LockedCounter(), tried = LockedCounter()
        let result = await runRouted(FileSender(config: config()), [item], phone,
                                     choose: { _ in asked.next() == 0 ? .quic : .ws },       // LAN when the file starts, the relay a moment after the break
                                     quic: { _, _, _, _, _ in _ = tried.next(); return .linkLost })
        #expect(result.sent == ["f.bin"], "no error, no retry button: the file just arrives")
        #expect(result.failures.isEmpty)
        #expect(tried.next() == 1, "QUIC was tried once, not again")
        #expect(phone.frames.count == 3, "and the file went over the WebSocket path (4 + 4 + 2 bytes)")
    }

    @Test func theWebSocketPathContinuesFromWhatThePhoneAlreadyHas() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)            // chunks 0, 1, 2
        let phone = FakePhone(.acksWithHave(2))         // the QUIC partial covers the first two chunks
        let asked = LockedCounter()
        let result = await runRouted(FileSender(config: config()), [item], phone,
                                     choose: { _ in asked.next() == 0 ? .quic : .ws }, quic: { _, _, _, _, _ in .linkLost })
        #expect(result.sent == ["f.bin"])
        #expect(phone.frames.map(\.seq).last == 2, "the last chunk always goes: it is what completes the file")
        #expect(phone.frames.map(\.seq).filter { $0 >= 2 }.count >= 1)
    }

    @Test func stillLookingLikeTheLanAfterTheBreakQuicIsTriedOnceMoreAndThatCanDeliver() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)
        let phone = FakePhone(.acks)
        let tried = LockedCounter()
        let result = await runRouted(FileSender(config: config()), [item], phone, choose: { _ in .quic },
                                     quic: { _, _, _, _, _ in tried.next() == 0 ? .linkLost : .delivered })
        #expect(result.sent == ["f.bin"])
        #expect(tried.next() == 2)
        #expect(phone.frames.isEmpty)
    }

    @Test func aSecondBreakEndsTheBatchAsALostConnectionNotAHang() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makeFile(10, name: "a.bin", in: dir), b = try makeFile(10, name: "b.bin", in: dir)
        let tried = LockedCounter()
        let result = await runRouted(FileSender(config: config()), [a, b], FakePhone(.acks), choose: { _ in .quic },
                                     quic: { _, _, _, _, _ in _ = tried.next(); return .linkLost })
        #expect(result.sent.isEmpty)
        #expect(result.failures.first?.reason == "Lost the connection to your phone")
        #expect(result.notSent == 1, "fatal: the second file would only wait out the same failure")
        #expect(tried.next() == 2, "one attempt and one more, no endless loop")
    }

    @Test func aBigFileThatCannotFollowToTheRelayWaitsAndNeverTouchesTheWebSocketPath() async throws {
        let big = OutgoingItem(url: URL(fileURLWithPath: "/nonexistent/big.bin"), name: "big.bin", dir: nil, size: FileFrame.maxTransferBytes + 1)
        let phone = FakePhone(.acks)
        let asked = LockedCounter()
        let result = await runRouted(FileSender(config: config()), [big], phone,
                                     choose: { _ in asked.next() == 0 ? .quic : .waitForLan }, quic: { _, _, _, _, _ in .linkLost })
        #expect(result.waiting == [big])
        #expect(result.failures.isEmpty)
        #expect(phone.frames.isEmpty)
    }

    // MARK: a phone that vanished without a goodbye (stage 2.11): the link still reads LAN

    private func runDoubting(_ sender: FileSender, _ item: OutgoingItem, answers: Bool, rechecks: LockedCounter,
                             onRecheck: @escaping @Sendable () -> Void = {}) async -> BatchResult {
        await withCheckedContinuation { done in
            sender.send(items: [item], transport: { _ in .lan }, choose: { _ in .quic }, quic: { _, _, _, _, _ in .linkLost },
                        recheckLan: { _ in _ = rechecks.next(); onRecheck(); return answers },
                        progress: { _ in }, done: { done.resume(returning: $0) })
        }
    }

    private var bigItem: OutgoingItem {
        OutgoingItem(url: URL(fileURLWithPath: "/nonexistent/big.bin"), name: "big.bin", dir: nil, size: FileFrame.maxTransferBytes + 1)
    }

    @Test func aBigFileWaitsWhenThePhoneDoesNotAnswerHoweverOftenThatHappens() async {
        let sender = FileSender(config: config()), rechecks = LockedCounter()
        for _ in 0..<5 {
            let result = await runDoubting(sender, bigItem, answers: false, rechecks: rechecks)
            #expect(result.waiting == [bigItem] && result.failures.isEmpty)
        }
        #expect(rechecks.next() == 5, "asked once per attempt pair")
    }

    @Test func aPhoneThatAnswersWhileQuicStaysBrokenFailsTheThirdTimeNotForEver() async {
        let sender = FileSender(config: config()), rechecks = LockedCounter()
        for _ in 0..<2 {
            let result = await runDoubting(sender, bigItem, answers: true, rechecks: rechecks)
            #expect(result.waiting == [bigItem])
        }
        let last = await runDoubting(sender, bigItem, answers: true, rechecks: rechecks)
        #expect(last.waiting.isEmpty)
        #expect(last.failures.first?.reason == "Lost the connection to your phone")
    }

    @Test func aFileTheWebSocketPathCanCarryNeverDoubtsTheLink() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let rechecks = LockedCounter()
        let result = await runDoubting(FileSender(config: config()), try makeFile(10, in: dir), answers: false, rechecks: rechecks)
        #expect(result.failures.first?.reason == "Lost the connection to your phone")
        #expect(rechecks.next() == 0)
    }

    @Test func aCancelWhileTheLinkIsRecheckedIsACancelNotAWait() async {
        let sender = FileSender(config: config())
        let result = await runDoubting(sender, bigItem, answers: false, rechecks: LockedCounter(), onRecheck: { sender.cancel() })
        #expect(result.cancelled && result.waiting.isEmpty)
    }

    @Test func aCancelWhileWaitingForTheLinkToSettleEndsTheFileAsCancelled() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let item = try makeFile(10, in: dir)
        let sender = FileSender(config: config())
        let result = await runRouted(sender, [item], FakePhone(.acks), choose: { _ in .quic }, quic: { _, _, _, _, _ in
            sender.cancel()
            return .linkLost
        })
        #expect(result.cancelled)
        #expect(result.sent.isEmpty)
    }

    @Test func aFileOverTheLimitOnTheWebSocketPathIsRefusedBeforeAnythingIsSent() async throws {
        let big = OutgoingItem(url: URL(fileURLWithPath: "/nonexistent/big.bin"), name: "big.bin", dir: nil, size: FileFrame.maxTransferBytes + 1)
        let phone = FakePhone(.acks)
        let result = await run(FileSender(config: config()), [big], phone)
        #expect(result.failures.first?.reason.contains("too large") == true)
        #expect(phone.frames.isEmpty)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; defer { n += 1 }; return n }
}
