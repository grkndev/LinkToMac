import Foundation
import Testing

/// The Mac's per-file QUIC send rules (stage 2.5) against a scripted stream and source: no network, no disk, no wall clock except where a
/// rate limit is the thing under test.
@Suite struct QuicFileSenderTests {
    // MARK: fakes

    /// A stream whose completions are released by the test, so flow control can be observed.
    private final class FakeStream: QuicFileStreamIO, @unchecked Sendable {
        struct Sent { let bytes: Int; let final: Bool; let completion: @Sendable (Bool) -> Void }
        private let lock = NSLock()
        private var _sent: [Sent] = []
        private var _messages: [([UInt8]?) -> Void] = []
        private var _cancels = 0
        private var _failSends = false

        var sent: [Sent] { lock.lock(); defer { lock.unlock() }; return _sent }
        var dataSends: [Sent] { sent.filter { !$0.final } }
        var cancels: Int { lock.lock(); defer { lock.unlock() }; return _cancels }

        func send(_ data: Data?, final: Bool, completion: @escaping @Sendable (Bool) -> Void) {
            lock.lock(); _sent.append(Sent(bytes: data?.count ?? 0, final: final, completion: completion)); let fail = _failSends; lock.unlock()
            if fail { completion(false) }
        }

        func receiveMessage(_ done: @escaping @Sendable ([UInt8]?) -> Void) {
            lock.lock(); _messages.append(done); lock.unlock()
        }

        func cancel() { lock.lock(); _cancels += 1; lock.unlock() }

        func failSends() { lock.lock(); _failSends = true; lock.unlock() }

        /// Answers the oldest unanswered read with `bytes` (nil = the stream ended).
        func answer(_ bytes: [UInt8]?) {
            lock.lock(); let next = _messages.isEmpty ? nil : _messages.removeFirst(); lock.unlock()
            next?(bytes)
        }

        /// Completes the first `count` sends that are still pending.
        func complete(_ count: Int, ok: Bool = true) {
            lock.lock(); let pending = Array(_sent.filter { !$0.final }.prefix(count + completed)); lock.unlock()
            for item in pending.dropFirst(completed) { item.completion(ok) }
            lock.lock(); completed = min(completed + count, pending.count); lock.unlock()
        }
        private var completed = 0
    }

    private final class FakeSource: QuicFileSource, @unchecked Sendable {
        let size: Int64
        private let lock = NSLock()
        private var _reads: [(offset: Int64, count: Int)] = []
        var mode = Mode.good
        enum Mode { case good, unreadable, short }
        init(size: Int64) { self.size = size }
        var reads: [(offset: Int64, count: Int)] { lock.lock(); defer { lock.unlock() }; return _reads }

        func read(offset: Int64, count: Int, done: @escaping @Sendable (Data?) -> Void) {
            lock.lock(); _reads.append((offset, count)); lock.unlock()
            switch mode {
            case .good: done(Data(repeating: 7, count: count))
            case .unreadable: done(nil)
            case .short: done(Data(repeating: 7, count: max(0, count - 1)))
            }
        }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _outcomes: [QuicFileSender.Outcome] = []
        private var _progress: [Int64] = []
        var outcomes: [QuicFileSender.Outcome] { lock.lock(); defer { lock.unlock() }; return _outcomes }
        var progress: [Int64] { lock.lock(); defer { lock.unlock() }; return _progress }
        func add(_ o: QuicFileSender.Outcome) { lock.lock(); _outcomes.append(o); lock.unlock() }
        func add(progress p: Int64) { lock.lock(); _progress.append(p); lock.unlock() }
    }

    private struct Rig {
        let stream = FakeStream()
        let source: FakeSource
        let recorder = Recorder()
        let queue = DispatchQueue(label: "test.sender")
        let sender: QuicFileSender

        init(size: Int64, config: QuicFileSender.Config = .init()) {
            source = FakeSource(size: size)
            let header = QuicFileStream.Header(dir: nil, id: "0a1b2c3d", mime: "application/octet-stream", mtime: 1, name: "f.bin", size: size)
            let recorder = recorder
            sender = QuicFileSender(io: stream, source: source, header: header, queue: queue, config: config,
                                    progress: { recorder.add(progress: $0) }, completion: { recorder.add($0) })
        }

        /// Lets every queued hop run (a completion hops onto the queue, which reads, which hops back, …).
        func settle() { for _ in 0..<12 { queue.sync {} } }

        func answerHave(_ have: Int64) { stream.answer(QuicFileStream.encodeHave(have)); settle() }
        func answerOk() { stream.answer(QuicFileStream.encodeResult(ok: true)); settle() }
    }

    private let mib = 1_048_576

    // MARK: the order of things

    @Test func theHeaderGoesFirstAndNoDataBeforeThePhoneAnswers() {
        let rig = Rig(size: Int64(3 * mib))
        rig.sender.start(); rig.settle()
        #expect(rig.stream.sent.count == 1)
        #expect(rig.stream.sent[0].final == false)
        #expect(rig.stream.dataSends.count == 1, "only the header so far")
        #expect(rig.source.reads.isEmpty, "nothing is read before the phone says where to start")
    }

    @Test func aHaveSkipsThoseBytesAndProgressStartsThere() {
        let rig = Rig(size: Int64(5 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(Int64(2 * mib))
        #expect(rig.source.reads.first?.offset == Int64(2 * mib))
        #expect(rig.recorder.progress.first == Int64(2 * mib))
    }

    @Test func theFinIsItsOwnEmptyFinalMessageAfterTheLastData() {
        let rig = Rig(size: Int64(2 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        let finals = rig.stream.sent.filter(\.final)
        #expect(finals.count == 1)
        #expect(finals[0].bytes == 0, "a final message that carries data lost the tail in stage 0.6")
        #expect(rig.stream.sent.last?.final == true)
        // header + 2 data blocks + the FIN, in that order
        #expect(rig.stream.sent.map(\.final) == [false, false, false, true])
    }

    @Test func theFinGoesRightAfterTheLastDataWithoutWaitingForItsCompletion() {
        let rig = Rig(size: Int64(mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        #expect(rig.stream.sent.last?.final == true, "no data completion has been released yet, and the FIN is already queued")
        #expect(rig.recorder.outcomes.isEmpty, "queued is not delivered")
    }

    @Test func aHaveEqualToTheSizeSendsOnlyTheFin() {
        let rig = Rig(size: Int64(2 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(Int64(2 * mib))
        #expect(rig.source.reads.isEmpty)
        #expect(rig.stream.sent.map(\.final) == [false, true])
        rig.answerOk()
        #expect(rig.recorder.outcomes == [.delivered(have: Int64(2 * mib))])
    }

    @Test func deliveredOnlyAfterThePhonesReceiptAndItNamesWhatThePhoneHeld() {
        let rig = Rig(size: Int64(2 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(Int64(mib))
        rig.stream.complete(10)
        rig.settle()
        #expect(rig.recorder.outcomes.isEmpty, "every byte handed over, still not delivered: the phone has not said so")
        rig.answerOk()
        #expect(rig.recorder.outcomes == [.delivered(have: Int64(mib))])
        #expect(rig.stream.cancels >= 1, "the stream is released at the end")
    }

    // MARK: flow control

    @Test func atMostFourBlocksAreQueuedUntilSomeCompleteThenMoreFollow() {
        let rig = Rig(size: Int64(20 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        #expect(rig.stream.dataSends.count - 1 == 4, "four 1 MiB blocks in flight (the header is the first send)")
        rig.stream.complete(3); rig.settle()   // the header's own completion first, then two blocks
        #expect(rig.stream.dataSends.count - 1 == 6, "two blocks completed, two more queued")
    }

    @Test func progressIsWhatTheStackHasTakenAndOnlyGrows() {
        let rig = Rig(size: Int64(8 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.stream.complete(4); rig.settle()   // the header, then three blocks
        let p = rig.recorder.progress
        #expect(p == p.sorted())
        #expect(p.last == Int64(3 * mib))
        #expect(p.last! < Int64(8 * mib))
    }

    // MARK: the phone says no

    @Test func aRefusalAtTheStartHasItsCodeAndNoDataIsRead() {
        let rig = Rig(size: Int64(mib))
        rig.sender.start(); rig.settle()
        rig.stream.answer(QuicFileStream.encodeResult(ok: false, err: .space)); rig.settle()
        #expect(rig.recorder.outcomes == [.refused(.space)])
        #expect(rig.source.reads.isEmpty)
    }

    @Test func aCodeFromANewerPhoneIsRefusedWithoutACode() {
        let rig = Rig(size: Int64(mib))
        rig.sender.start(); rig.settle()
        let json = Array("{\"err\":\"newer\",\"ok\":false}".utf8)
        rig.stream.answer([UInt8(json.count >> 8), UInt8(json.count & 0xff)] + json); rig.settle()
        #expect(rig.recorder.outcomes == [.refused(nil)])
    }

    @Test func gibberishInsteadOfAHaveIsABrokenTransfer() {
        let rig = Rig(size: Int64(mib))
        rig.sender.start(); rig.settle()
        rig.stream.answer(Array("\u{0}\u{2}{}".utf8)); rig.settle()
        #expect(rig.recorder.outcomes == [.broke])
    }

    @Test func aHaveBeyondTheSizeIsNotBelieved() {
        let rig = Rig(size: Int64(mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(Int64(mib) + 1)
        #expect(rig.recorder.outcomes == [.broke])
        #expect(rig.source.reads.isEmpty)
    }

    @Test func aRefusedReceiptIsRefusedAndNotDelivered() {
        let rig = Rig(size: Int64(mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.stream.answer(QuicFileStream.encodeResult(ok: false, err: .write)); rig.settle()
        #expect(rig.recorder.outcomes == [.refused(.write)])
    }

    @Test func aStreamThatEndsBeforeTheReceiptIsBroken() {
        let rig = Rig(size: Int64(mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.stream.answer(nil); rig.settle()
        #expect(rig.recorder.outcomes == [.broke])
    }

    // MARK: things that break

    @Test func aFailedSendIsABrokenTransferAndTheStreamIsDropped() {
        let rig = Rig(size: Int64(4 * mib), config: .init(answerGrace: .milliseconds(50)))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.stream.complete(1, ok: false); rig.settle()
        #expect(rig.recorder.outcomes.isEmpty, "the phone's answer may still be on its way")
        Thread.sleep(forTimeInterval: 0.3); rig.settle()
        #expect(rig.recorder.outcomes == [.broke])
        #expect(rig.stream.cancels >= 1)
    }

    // MARK: the phone says no in the middle (stage 2.9)

    @Test func aRefusalWhileTheBodyFlowsIsARefusalAndNothingMoreIsRead() {
        for code in [QuicFileStream.WireError.cancelled, .write, .space] {
            let rig = Rig(size: Int64(20 * mib))
            rig.sender.start(); rig.settle()
            rig.answerHave(0)
            rig.stream.answer(QuicFileStream.encodeResult(ok: false, err: code)); rig.settle()
            #expect(rig.recorder.outcomes == [.refused(code)])
            let reads = rig.source.reads.count
            rig.stream.complete(4); rig.settle()
            #expect(rig.source.reads.count == reads && rig.recorder.outcomes.count == 1)
            #expect(rig.stream.cancels >= 1)
        }
    }

    @Test func anAnswerThatComesAfterTheStreamWasStoppedStillCounts() {
        let rig = Rig(size: Int64(20 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        let sent = rig.stream.sent.count
        rig.stream.complete(1, ok: false); rig.settle()
        #expect(rig.stream.sent.count == sent, "a stream that failed gets no more data")
        rig.stream.answer(QuicFileStream.encodeResult(ok: false, err: .cancelled)); rig.settle()
        #expect(rig.recorder.outcomes == [.refused(.cancelled)], "not a broken link: that would send the file again by itself")
    }

    @Test func aStreamThatEndsWithoutAnAnswerMidBodyIsBrokenAtOnce() {
        let rig = Rig(size: Int64(20 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.stream.answer(nil); rig.settle()
        #expect(rig.recorder.outcomes == [.broke])
    }

    @Test func anOkBeforeTheBodyEndedIsNotADelivery() {
        let rig = Rig(size: Int64(20 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.answerOk()
        #expect(rig.recorder.outcomes == [.broke])
    }

    @Test func aSourceThatCannotBeReadEndsAsChangedAndDropsTheStream() {
        let rig = Rig(size: Int64(2 * mib))
        rig.source.mode = .unreadable
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        #expect(rig.recorder.outcomes == [.sourceChanged])
        #expect(rig.stream.cancels >= 1, "a dropped stream is a broken transfer: the phone keeps its partial file")
    }

    @Test func aSourceThatGivesLessThanTheHeaderPromisedEndsAsChanged() {
        let rig = Rig(size: Int64(2 * mib))
        rig.source.mode = .short
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        #expect(rig.recorder.outcomes == [.sourceChanged])
        #expect(rig.stream.sent.allSatisfy { !$0.final } || rig.stream.sent.filter(\.final).isEmpty, "no FIN for a file that was not all there")
    }

    // MARK: cancel and exactly-once

    @Test func aCancelEndsItOnceAndDropsTheStream() {
        let rig = Rig(size: Int64(20 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.sender.cancel(); rig.settle()
        #expect(rig.recorder.outcomes == [.cancelled])
        #expect(rig.stream.cancels >= 1)
    }

    @Test func nothingAfterTheEndChangesTheOutcome() {
        let rig = Rig(size: Int64(4 * mib))
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.sender.cancel(); rig.settle()
        rig.stream.complete(4, ok: false); rig.settle()   // late failures
        rig.answerOk()                                    // a late receipt
        rig.sender.cancel(); rig.settle()                 // and another cancel
        #expect(rig.recorder.outcomes == [.cancelled], "exactly one outcome, the first")
    }

    @Test func aCancelBeforeTheStartNeverOpensTheTransfer() {
        let rig = Rig(size: Int64(mib))
        rig.sender.cancel(); rig.settle()
        rig.sender.start(); rig.settle()
        #expect(rig.recorder.outcomes == [.cancelled])
        #expect(rig.stream.sent.isEmpty, "not even the header")
    }

    // MARK: the rate limit

    @Test func withARateLimitBlocksAreSmallAndMostOfOneMiBIsQueued() {
        var config = QuicFileSender.Config()
        config.burst = 65_536
        let rig = Rig(size: Int64(20 * mib), config: config)
        rig.sender.setRate(1_000_000_000); rig.settle()   // fast enough that tokens never hold anything back
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        Thread.sleep(forTimeInterval: 0.05); rig.settle()
        let blocks = rig.stream.dataSends.dropFirst()
        #expect(blocks.allSatisfy { $0.bytes == 65_536 })
        #expect(blocks.count * 65_536 <= mib, "never more than 1 MiB queued while limited")
        #expect(blocks.count >= 8, "and it does fill that window")
    }

    @Test func aSlowRateReleasesBlocksOnTheBucketsSchedule() {
        var config = QuicFileSender.Config()
        config.burst = 65_536
        let rig = Rig(size: Int64(4 * mib), config: config)
        rig.sender.setRate(655_360); rig.settle()         // 10 blocks of 64 KiB per second
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        #expect(rig.stream.dataSends.dropFirst().count == 1, "the burst allows one block at once")
        Thread.sleep(forTimeInterval: 0.45); rig.settle()
        let count = rig.stream.dataSends.dropFirst().count
        #expect(count >= 3 && count <= 8, "about one block per 100 ms: \(count)")
    }

    @Test func removingTheLimitMidTransferGoesBackToBigBlocks() {
        var config = QuicFileSender.Config()
        config.burst = 65_536
        let rig = Rig(size: Int64(40 * mib), config: config)
        rig.sender.setRate(655_360); rig.settle()
        rig.sender.start(); rig.settle()
        rig.answerHave(0)
        rig.sender.setRate(0); rig.settle()
        Thread.sleep(forTimeInterval: 0.25); rig.settle()   // a block being waited for finishes waiting, then big blocks follow
        #expect(rig.stream.dataSends.contains { $0.bytes == mib })
    }
}
