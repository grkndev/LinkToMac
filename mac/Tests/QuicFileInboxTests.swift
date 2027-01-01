import Foundation
import Testing

/// Stage 2.4: the disk half of receiving a file over QUIC, on a real temporary folder with a stand-in for the volumes.
@Suite struct QuicFileInboxTests {
    private typealias Rules = QuicFileReceiverRules
    private let mib = 1_048_576

    /// Two folders in one temporary root, a fake disk, and the inbox over them.
    private struct Rig {
        let root: URL
        let inbox: QuicFileInbox
        let qpartDir: URL
        let saveDir: URL

        func qpart(_ id: String) -> URL { qpartDir.appendingPathComponent("\(id).qpart") }
        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    /// Tells `partial` for anything under the inbox folder and `destination` for anything else; both are changeable per test.
    private struct FakeProbe: QuicVolumeProbe {
        let qpartDir: URL
        var partial = Rules.Volume(id: "A", free: .max / 2)
        var destination = Rules.Volume(id: "A", free: .max / 2)
        func volume(at url: URL) -> Rules.Volume? {
            url.path.hasPrefix(qpartDir.path) ? partial : destination
        }
    }

    private func rig(partial: Rules.Volume = .init(id: "A", free: .max / 2), destination: Rules.Volume = .init(id: "A", free: .max / 2),
                     saveDir: URL? = nil, mover: @escaping QuicFileInbox.Mover = QuicFileInbox.systemMover) -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("l2m-qinbox-\(UUID().uuidString)", isDirectory: true)
        let qpartDir = root.appendingPathComponent("inbox", isDirectory: true)
        let save = saveDir ?? root.appendingPathComponent("save", isDirectory: true)
        var probe = FakeProbe(qpartDir: qpartDir)
        probe.partial = partial
        probe.destination = destination
        let inbox = QuicFileInbox(directory: qpartDir, destination: { save }, probe: probe, mover: mover)
        return Rig(root: root, inbox: inbox, qpartDir: qpartDir, saveDir: save)
    }

    private func header(id: String = "0123abcd", size: Int, name: String = "a.bin", dir: String? = nil) -> QuicFileStream.Header {
        .init(dir: dir, id: id, mime: "application/octet-stream", mtime: 1_700_000_000, name: name, size: Int64(size))
    }

    private func bytes(_ count: Int, seed: Int = 0) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &+ seed) &* 31 &+ 7) })
    }

    /// A flag one thread raises and a test polls (a semaphore may not be waited on inside an async test).
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        func raise() { lock.lock(); raised = true; lock.unlock() }
        var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return raised }
    }

    // The inbox answers through completions on its own queue; these turn them into awaits.
    private func offer(_ r: Rig, _ h: QuicFileStream.Header) async -> QuicFileInbox.OfferResult {
        await withCheckedContinuation { continuation in r.inbox.offer(h) { continuation.resume(returning: $0) } }
    }

    private func write(_ r: Rig, _ t: QuicFileInbox.Ticket, _ d: Data) async -> QuicFileInbox.WriteResult {
        await withCheckedContinuation { continuation in r.inbox.write(t, d) { continuation.resume(returning: $0) } }
    }

    /// The result, and whether the saved file existed at the moment the answer was given.
    private func finish(_ r: Rig, _ t: QuicFileInbox.Ticket) async -> (QuicFileInbox.FinishResult, existedAtAnswer: Bool) {
        await withCheckedContinuation { continuation in
            r.inbox.finish(t) { result in
                var exists = false
                if case let .saved(url) = result { exists = FileManager.default.fileExists(atPath: url.path) }
                continuation.resume(returning: (result, exists))
            }
        }
    }

    private func abandon(_ r: Rig, _ t: QuicFileInbox.Ticket) async {
        r.inbox.abandon(t)
        await sync(r)   // the inbox queue is serial: once this offer answers, the abandon before it has run
    }

    /// Waits until everything queued so far has run.
    private func sync(_ r: Rig) async {
        _ = await withCheckedContinuation { (c: CheckedContinuation<Int, Never>) in r.inbox.scan(now: .distantPast) { c.resume(returning: $0.removed) } }
    }

    private func accepted(_ result: QuicFileInbox.OfferResult) -> (have: Int64, ticket: QuicFileInbox.Ticket)? {
        if case let .accepted(have, ticket) = result { return (have, ticket) }
        return nil
    }

    // MARK: the folder

    @Test func theInboxFolderIsExcludedFromBackup() async throws {
        let r = rig(); defer { r.cleanUp() }
        _ = await offer(r, header(size: 10))
        let values = try r.qpartDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test func theFlagIsSetAgainWhenSomeoneRemovedIt() async throws {
        let r = rig(); defer { r.cleanUp() }
        _ = await offer(r, header(id: "11111111", size: 10))
        var url = r.qpartDir
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try url.setResourceValues(values)
        _ = await offer(r, header(id: "22222222", size: 10))
        // Looked for on the disk, and for a moment: under load macOS writes the mark shortly AFTER `setResourceValues` has returned, and
        // `resourceValues` goes on answering with the `false` from above.
        var marked = false
        for _ in 0 ..< 200 where !marked {
            marked = getxattr(r.qpartDir.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0
            if !marked { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(marked)
    }

    @Test func theDefaultFolderIsUnderApplicationSupportNotTemporary() {
        let path = QuicFileInbox.defaultDirectory.path
        #expect(path.contains("Application Support/LinkToMac/inbox"))
        #expect(!path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }

    // MARK: offer

    @Test func theQpartIsNamedAfterTheIdAndCreatedOnlyOnAccept() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = accepted(await offer(r, header(id: "0123abcd", size: 100)))
        #expect(a?.have == 0)
        #expect(FileManager.default.fileExists(atPath: r.qpart("0123abcd").path))
    }

    @Test func aBadIdCreatesNothingAnywhere() async throws {
        let r = rig(); defer { r.cleanUp() }
        // The id would walk out of the folder if it were ever used as a name.
        let result = await offer(r, header(id: "../escape", size: 100))
        #expect(result == .refused(.badId))
        #expect(!FileManager.default.fileExists(atPath: r.root.appendingPathComponent("escape.qpart").path))
        #expect(!FileManager.default.fileExists(atPath: r.qpartDir.appendingPathComponent("../escape.qpart").path))
        #expect(!r.inbox.hasActive)
    }

    @Test func anOfferWithNoRoomCreatesNoFileAndTakesNoSlot() async throws {
        let r = rig(partial: .init(id: "A", free: 10)); defer { r.cleanUp() }
        #expect(await offer(r, header(size: 100)) == .refused(.space))
        #expect(!FileManager.default.fileExists(atPath: r.qpart("0123abcd").path))
        #expect(!r.inbox.hasActive)
    }

    @Test func theSecondOfferWithTheSameIdIsBusyAndTheThirdIsTooMany() async throws {
        let r = rig(); defer { r.cleanUp() }
        _ = await offer(r, header(id: "11111111", size: 10))
        #expect(await offer(r, header(id: "11111111", size: 10)) == .refused(.busy))
        _ = await offer(r, header(id: "22222222", size: 10))
        #expect(await offer(r, header(id: "33333333", size: 10)) == .refused(.tooMany))
    }

    @Test func hasActiveFollowsTheTransfers() async throws {
        let r = rig(); defer { r.cleanUp() }
        #expect(!r.inbox.hasActive)
        let a = try #require(accepted(await offer(r, header(id: "11111111", size: 10))))
        #expect(r.inbox.hasActive)
        await abandon(r, a.ticket)
        #expect(!r.inbox.hasActive)
    }

    // MARK: resume

    @Test func resumeCutsThePartialToTheLastWholeBlockAndKeepsItsStart() async throws {
        let r = rig(); defer { r.cleanUp() }
        try FileManager.default.createDirectory(at: r.qpartDir, withIntermediateDirectories: true)
        let existing = bytes(3 * mib + mib / 2)               // 3.5 MiB on disk
        try existing.write(to: r.qpart("0123abcd"))
        let a = try #require(accepted(await offer(r, header(size: 10 * mib))))
        #expect(a.have == Int64(3 * mib))
        let onDisk = try Data(contentsOf: r.qpart("0123abcd"))
        #expect(onDisk.count == 3 * mib)
        #expect(onDisk == existing.prefix(3 * mib))
    }

    @Test func aResumedTransferEndsWithTheWholeFile() async throws {
        let r = rig(); defer { r.cleanUp() }
        let whole = bytes(5 * mib + 123)
        try FileManager.default.createDirectory(at: r.qpartDir, withIntermediateDirectories: true)
        try whole.prefix(2 * mib + 77).write(to: r.qpart("0123abcd"))
        let a = try #require(accepted(await offer(r, header(size: whole.count))))
        #expect(a.have == Int64(2 * mib))
        #expect(await write(r, a.ticket, whole.suffix(from: Int(a.have))) == .ok)
        let (result, existed) = await finish(r, a.ticket)
        guard case let .saved(url) = result else { Issue.record("not saved: \(result)"); return }
        #expect(existed)
        #expect(try Data(contentsOf: url) == whole)
    }

    @Test func aPartialLongerThanTheFileStartsOver() async throws {
        let r = rig(); defer { r.cleanUp() }
        try FileManager.default.createDirectory(at: r.qpartDir, withIntermediateDirectories: true)
        try bytes(2 * mib).write(to: r.qpart("0123abcd"))
        let a = try #require(accepted(await offer(r, header(size: mib))))
        #expect(a.have == 0)
        #expect(try Data(contentsOf: r.qpart("0123abcd")).isEmpty)
    }

    // MARK: finishing

    @Test func savedIsAnsweredOnlyAfterTheFileIsInPlace() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 300))))
        #expect(await write(r, a.ticket, bytes(300)) == .ok)
        let (result, existedAtAnswer) = await finish(r, a.ticket)
        guard case let .saved(url) = result else { Issue.record("not saved: \(result)"); return }
        #expect(existedAtAnswer)
        #expect(url.deletingLastPathComponent().standardizedFileURL == r.saveDir.standardizedFileURL)
        #expect(url.lastPathComponent == "a.bin")
        #expect(!FileManager.default.fileExists(atPath: r.qpart("0123abcd").path))
        #expect(!r.inbox.hasActive)
    }

    @Test func theSlotStaysActiveForAsLongAsTheMoveTakesAndOtherTransfersAreNotBlockedByIt() async throws {
        // A slow move stands in for a copy to another disk: no byte moves over the connection meanwhile, but the transfer is still running.
        let entered = Flag(), release = DispatchSemaphore(value: 0)
        let r = rig(mover: { file, folder, header in
            entered.raise()
            _ = release.wait(timeout: .now() + 10)   // runs on the inbox's move queue, not in an async context
            return try QuicFileInbox.systemMover(file, folder, header)
        })
        defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(id: "11111111", size: 4))))
        #expect(await write(r, a.ticket, bytes(4)) == .ok)
        async let finished = finish(r, a.ticket)
        var waited = 0
        while !entered.isRaised, waited < 100 { try await Task.sleep(for: .milliseconds(50)); waited += 1 }
        #expect(entered.isRaised, "the move never started")
        #expect(r.inbox.hasActive, "the session would be called idle while the file is being copied")

        // The inbox is not stuck behind the copy: a second transfer is offered, written and abandoned meanwhile; the same id is still busy.
        #expect(await offer(r, header(id: "11111111", size: 4)) == .refused(.busy))
        let b = try #require(accepted(await offer(r, header(id: "22222222", size: 4))))
        #expect(await write(r, b.ticket, bytes(4)) == .ok)
        await abandon(r, b.ticket)
        #expect(r.inbox.hasActive, "the first transfer is still being moved")

        release.signal()
        guard case .saved = await finished.0 else { Issue.record("not saved"); return }
        #expect(!r.inbox.hasActive, "nothing is running any more")
    }

    @Test func aFailingMoveAlsoGivesTheSlotBack() async throws {
        struct Boom: Error {}
        let r = rig(mover: { _, _, _ in throw Boom() }); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 4))))
        #expect(await write(r, a.ticket, bytes(4)) == .ok)
        #expect(await finish(r, a.ticket).0 == .failed(.write))
        #expect(!r.inbox.hasActive)
        #expect(FileManager.default.fileExists(atPath: r.qpart("0123abcd").path), "the .qpart stays for a retry")
    }

    @Test func aNameClashBecomesNameTwo() async throws {
        let r = rig(); defer { r.cleanUp() }
        try FileManager.default.createDirectory(at: r.saveDir, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: r.saveDir.appendingPathComponent("a.bin"))
        let a = try #require(accepted(await offer(r, header(size: 4))))
        #expect(await write(r, a.ticket, bytes(4)) == .ok)
        guard case let .saved(url) = await finish(r, a.ticket).0 else { Issue.record("not saved"); return }
        #expect(url.lastPathComponent == "a 2.bin")
        #expect(try Data(contentsOf: r.saveDir.appendingPathComponent("a.bin")) == Data("old".utf8))
    }

    @Test func theSendersFolderIsRecreatedUnderTheSaveFolder() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 4, dir: "photos/../2026"))))
        #expect(await write(r, a.ticket, bytes(4)) == .ok)
        guard case let .saved(url) = await finish(r, a.ticket).0 else { Issue.record("not saved"); return }
        // `..` is dropped by the same sanitiser the WebSocket path uses.
        #expect(url.path.hasSuffix("/save/photos/2026/a.bin"))
    }

    @Test func aShortBodyIsASizeErrorAndTheQpartIsDeleted() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 100))))
        #expect(await write(r, a.ticket, bytes(99)) == .ok)
        #expect(await finish(r, a.ticket).0 == .failed(.size))
        #expect(!FileManager.default.fileExists(atPath: r.qpart("0123abcd").path))
        #expect(!r.inbox.hasActive)
    }

    @Test func aLongBodyIsAnOverflowAndTheQpartIsDeleted() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 100))))
        #expect(await write(r, a.ticket, bytes(60)) == .ok)
        #expect(await write(r, a.ticket, bytes(41)) == .overflow)
        #expect(!FileManager.default.fileExists(atPath: r.qpart("0123abcd").path))
        #expect(!r.inbox.hasActive)
    }

    @Test func anUnwritableSaveFolderIsAWriteErrorAndTheQpartStays() async throws {
        // The "save folder" is a regular file, so creating anything under it fails.
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("l2m-blocker-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let r = rig(saveDir: blocker); defer { r.cleanUp() }
        let whole = bytes(2 * mib)
        let a = try #require(accepted(await offer(r, header(size: whole.count))))
        #expect(await write(r, a.ticket, whole) == .ok)
        #expect(await finish(r, a.ticket).0 == .failed(.write))
        // Kept for a retry, which finds the whole file there and only moves it.
        #expect(try Data(contentsOf: r.qpart("0123abcd")) == whole)
        #expect(!r.inbox.hasActive)
        let retry = try #require(accepted(await offer(r, header(size: whole.count))))
        #expect(retry.have == Int64(2 * mib))
    }

    @Test func anEmptyFileIsSaved() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 0, name: "empty.txt"))))
        guard case let .saved(url) = await finish(r, a.ticket).0 else { Issue.record("not saved"); return }
        #expect(try Data(contentsOf: url).isEmpty)
    }

    // MARK: abandon

    @Test func abandonFreesTheSlotAndKeepsTheBytes() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 5 * mib))))
        #expect(await write(r, a.ticket, bytes(2 * mib)) == .ok)
        await abandon(r, a.ticket)
        #expect(!r.inbox.hasActive)
        #expect(try Data(contentsOf: r.qpart("0123abcd")).count == 2 * mib)
        // The same id is accepted again and resumes where it was.
        let again = try #require(accepted(await offer(r, header(size: 5 * mib))))
        #expect(again.have == Int64(2 * mib))
    }

    @Test func aLateCallOfAnOldStreamDoesNotTouchTheNewTransfer() async throws {
        let r = rig(); defer { r.cleanUp() }
        let old = try #require(accepted(await offer(r, header(size: 10))))
        await abandon(r, old.ticket)
        let new = try #require(accepted(await offer(r, header(size: 10))))
        #expect(old.ticket != new.ticket)
        // The old stream's write, abandon and finish all arrive late and are ignored.
        #expect(await write(r, old.ticket, bytes(10)) == .failed)
        await abandon(r, old.ticket)
        #expect(await finish(r, old.ticket).0 == .failed(.write))
        #expect(r.inbox.hasActive)
        #expect(await write(r, new.ticket, bytes(10)) == .ok)
        guard case .saved = await finish(r, new.ticket).0 else { Issue.record("new transfer was disturbed"); return }
    }

    @Test func aWriteWithoutATransferFails() async throws {
        let r = rig(); defer { r.cleanUp() }
        #expect(await write(r, .init(id: "0123abcd", serial: 99), bytes(1)) == .failed)
    }

    // MARK: scan (stage 2.6)

    private func scan(_ r: Rig, now: Date = Date()) async -> QuicFileInbox.ScanResult {
        await withCheckedContinuation { (c: CheckedContinuation<QuicFileInbox.ScanResult, Never>) in r.inbox.scan(now: now) { c.resume(returning: $0) } }
    }

    private func plant(_ r: Rig, _ name: String, bytes count: Int = 1, age hours: Double, now: Date) throws -> URL {
        try FileManager.default.createDirectory(at: r.qpartDir, withIntermediateDirectories: true)
        let url = r.qpartDir.appendingPathComponent(name)
        try Data(count: count).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-hours * 3600)], ofItemAtPath: url.path)
        return url
    }

    @Test func scanRemovesOnlyOldPartialsAndListsTheRest() async throws {
        let r = rig(); defer { r.cleanUp() }
        let now = Date()
        let old = try plant(r, "aaaaaaaa.qpart", bytes: 5, age: 7, now: now)
        let fresh = try plant(r, "bbbbbbbb.qpart", bytes: 3_000_000, age: 5, now: now)
        let result = await scan(r, now: now)
        #expect(result.removed == 1)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(result.partials.map(\.id) == ["bbbbbbbb"])
        #expect(result.partials.first?.size == 3_000_000, "size is the file's length")
        #expect(abs((result.partials.first?.lastWrite.timeIntervalSince(now.addingTimeInterval(-5 * 3600))) ?? 99) < 1, "last write is the file's mtime")
    }

    @Test func exactlySixHoursIsStillKeptAndAnInstantMoreIsNot() async throws {
        let r = rig(); defer { r.cleanUp() }
        let now = Date()
        let edge = try plant(r, "11111111.qpart", age: 6, now: now)
        let over = try plant(r, "22222222.qpart", age: 6, now: now)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-6 * 3600 - 1)], ofItemAtPath: over.path)
        let result = await scan(r, now: now)
        #expect(FileManager.default.fileExists(atPath: edge.path))
        #expect(!FileManager.default.fileExists(atPath: over.path))
        #expect(result.removed == 1 && result.partials.map(\.id) == ["11111111"])
    }

    @Test func aNameThatIsNotAnIdPlusQpartIsNeverTouchedNorListedHoweverOld() async throws {
        let r = rig(); defer { r.cleanUp() }
        let now = Date()
        let names = ["notes.qpart", "1234567.qpart", "123456789.qpart", "ABCDEFAB.qpart", "0123abcd.part", "0123abcd", "0123abcd.qpart.bak", "a.b.qpart", ".qpart", "0123abcg.qpart"]
        let urls = try names.map { try plant(r, $0, age: 100, now: now) }
        let result = await scan(r, now: now)
        #expect(result.removed == 0)
        #expect(result.partials.isEmpty)
        for url in urls { #expect(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) must be left alone") }
    }

    // MARK: what a partial is (stage 2.9)

    private func sidecar(_ r: Rig, _ id: String = "0123abcd") -> URL { r.qpartDir.appendingPathComponent("\(id).json") }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private func discard(_ r: Rig, _ id: String) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in r.inbox.discard(id) { c.resume(returning: $0) } }
    }

    @Test func aStoppedTransferIsListedWithItsNameFolderAndWholeSize() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 100, name: "tatil.mov", dir: "Film/2024"))))
        #expect(await write(r, a.ticket, bytes(40)) == .ok)
        await abandon(r, a.ticket)
        let found = try #require(await scan(r).partials.first)
        #expect(found.name == "tatil.mov" && found.dir == "Film/2024" && found.total == 100 && found.size == 40)
    }

    @Test func theDescriptionGoesWithThePartialHoweverItEnds() async throws {
        let r = rig(); defer { r.cleanUp() }
        let done = try #require(accepted(await offer(r, header(size: 10))))
        #expect(exists(sidecar(r)))
        _ = await write(r, done.ticket, bytes(10))
        _ = await finish(r, done.ticket)
        #expect(!exists(sidecar(r)), "saved")
        let short = try #require(accepted(await offer(r, header(size: 10))))
        _ = await write(r, short.ticket, bytes(3))
        _ = await finish(r, short.ticket)
        #expect(!exists(sidecar(r)), "short: the partial is deleted")
        let long = try #require(accepted(await offer(r, header(size: 10))))
        _ = await write(r, long.ticket, bytes(11))
        #expect(!exists(sidecar(r)), "overflow: the partial is deleted")
    }

    @Test func anExpiredPartialTakesItsDescriptionAlongAndAnOrphanIsRemoved() async throws {
        let r = rig(); defer { r.cleanUp() }
        let now = Date()
        _ = try plant(r, "aaaaaaaa.qpart", age: 7, now: now)
        for name in ["aaaaaaaa.json", "bbbbbbbb.json", "notes.json", "ABCDEFAB.json"] { _ = try plant(r, name, age: 0, now: now) }
        let result = await scan(r, now: now)
        #expect(result.removed == 1 && result.partials.isEmpty)
        #expect(!exists(sidecar(r, "aaaaaaaa")) && !exists(sidecar(r, "bbbbbbbb")))
        #expect(exists(r.qpartDir.appendingPathComponent("notes.json")) && exists(sidecar(r, "ABCDEFAB")), "not ours: left alone")
    }

    @Test func aPartialWithoutOrWithABrokenDescriptionIsStillListed() async throws {
        let r = rig(); defer { r.cleanUp() }
        let now = Date()
        _ = try plant(r, "aaaaaaaa.qpart", bytes: 5, age: 1, now: now)
        _ = try plant(r, "bbbbbbbb.qpart", bytes: 6, age: 2, now: now)
        try Data("{\"name\":".utf8).write(to: sidecar(r, "bbbbbbbb"))
        let found = await scan(r, now: now).partials
        #expect(found.map(\.id) == ["aaaaaaaa", "bbbbbbbb"])
        #expect(found.allSatisfy { $0.name == nil && $0.total == nil })
    }

    @Test func discardRemovesAQuietPartialAndNeverARunningOne() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 10))))
        _ = await write(r, a.ticket, bytes(4))
        #expect(await discard(r, "0123abcd") == false, "it is arriving")
        #expect(exists(r.qpart("0123abcd")) && exists(sidecar(r)))
        await abandon(r, a.ticket)
        #expect(await discard(r, "0123abcd"))
        #expect(!exists(r.qpart("0123abcd")) && !exists(sidecar(r)))
        #expect(await discard(r, "0123abcd") == false, "gone already")
        #expect(await discard(r, "../../etc") == false, "an id never becomes a path")
    }

    @Test func aTransferInProgressIsNeitherDeletedNorListed() async throws {
        let r = rig(); defer { r.cleanUp() }
        let a = try #require(accepted(await offer(r, header(size: 10))))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-9 * 3600)], ofItemAtPath: r.qpart("0123abcd").path)
        let result = await scan(r)
        #expect(result.removed == 0 && result.partials.isEmpty)
        #expect(await write(r, a.ticket, bytes(10)) == .ok)
    }

    @Test func aFolderThatDoesNotExistHasNothingToScan() async {
        let r = rig(); defer { r.cleanUp() }
        let result = await scan(r)
        #expect(result == QuicFileInbox.ScanResult(removed: 0, partials: []))
    }

    @Test func thePartialsComeNewestFirstAndTheSameTimeByIdAscending() async throws {
        let r = rig(); defer { r.cleanUp() }
        let now = Date()
        _ = try plant(r, "cccccccc.qpart", age: 3, now: now)
        _ = try plant(r, "aaaaaaaa.qpart", age: 1, now: now)
        _ = try plant(r, "bbbbbbbb.qpart", age: 1, now: now)
        let result = await scan(r, now: now)
        #expect(result.partials.map(\.id) == ["aaaaaaaa", "bbbbbbbb", "cccccccc"], "newest first; the same time by id, ascending")
    }

    // A restart is a new inbox over the same folder: what was written before is found again, and the next offer for that id resumes.
    @Test func aNewInboxAfterARestartFindsThePartialAndResumesAtTheLastWholeMiB() async throws {
        let first = rig(); defer { first.cleanUp() }
        let now = Date()
        _ = try plant(first, "0123abcd.qpart", bytes: 3 * 1_048_576 + 524_288, age: 1, now: now)
        let save = first.saveDir
        let restarted = Rig(root: first.root, inbox: QuicFileInbox(directory: first.qpartDir, destination: { save }, probe: FakeProbe(qpartDir: first.qpartDir)),
                            qpartDir: first.qpartDir, saveDir: first.saveDir)
        let scanned = await scan(restarted, now: now)
        #expect(scanned.partials.map(\.id) == ["0123abcd"])
        #expect(scanned.partials.first?.size == Int64(3 * 1_048_576 + 524_288))
        let a = try #require(accepted(await offer(restarted, header(size: 8 * 1_048_576))))
        #expect(a.have == Int64(3 * 1_048_576), "rounded DOWN to a whole MiB: the torn last block is written again")
        #expect(try FileManager.default.attributesOfItem(atPath: restarted.qpart("0123abcd").path)[.size] as? Int == 3 * 1_048_576, "and the file is cut there")
    }

    // MARK: the real disk probe

    @Test func theSystemProbeReadsARealVolume() throws {
        let volume = try #require(SystemVolumeProbe().volume(at: FileManager.default.temporaryDirectory))
        #expect(volume.free > 0)
        #expect(!volume.id.isEmpty)
    }

    @Test func theSystemProbeAsksTheNearestExistingParentOfAMissingFolder() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("l2m-nope-\(UUID().uuidString)/deeper/still")
        let probe = SystemVolumeProbe()
        // Only the identifier is compared: the free figure moves between two calls (anything writing to the disk changes it).
        let asked = try #require(probe.volume(at: missing))
        let parent = try #require(probe.volume(at: FileManager.default.temporaryDirectory))
        #expect(asked.id == parent.id)
        #expect(asked.free > 0)
    }
}
