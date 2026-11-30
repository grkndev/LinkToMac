import Foundation
import Testing

/// Stage 2.4: the Mac's rules for ONE incoming QUIC file. Pure values in, a decision out; the free-space limits are tried exactly at the edge
/// (one byte less is refused, the exact figure is taken).
@Suite struct QuicFileReceiverTests {
    private typealias Rules = QuicFileReceiverRules
    private let mib: Int64 = 1_048_576
    private let margin = QuicFileReceiverRules.spaceMargin

    private func header(id: String = "0123abcd", size: Int64 = 10 * 1_048_576) -> QuicFileStream.Header {
        .init(dir: nil, id: id, mime: "application/octet-stream", mtime: 1_700_000_000, name: "a.bin", size: size)
    }

    private func decide(_ h: QuicFileStream.Header, active: Set<String> = [], existing: Int64? = nil,
                        partial: Rules.Volume = .init(id: "A", free: .max / 2),
                        destination: Rules.Volume = .init(id: "A", free: .max / 2)) -> Rules.Decision {
        Rules.decide(header: h, activeIds: active, existingLength: existing, partial: partial, destination: destination)
    }

    // MARK: the id is a file name

    @Test(arguments: ["../x", "../../etc", "ABCDEF01", "0123ABCD", "abc", "0123abc", "0123abcde", "0123abcg", "", "0123 abc", "/abcdef1", "abcdef1\u{0}"])
    func aBadIdIsRefusedBeforeAnythingElse(id: String) {
        // A tiny disk and a full house as well: the id check still comes first.
        let d = decide(header(id: id), active: ["11111111", "22222222"], partial: .init(id: "A", free: 0), destination: .init(id: "B", free: 0))
        #expect(d == .refuse(.badId))
    }

    @Test func aWellFormedIdIsTaken() {
        #expect(decide(header(id: "0123abcd")) == .accept(have: 0, reuseExisting: false))
        #expect(decide(header(id: "ffffffff")) == .accept(have: 0, reuseExisting: false))
        #expect(decide(header(id: "00000000")) == .accept(have: 0, reuseExisting: false))
    }

    // MARK: limits

    @Test func aThirdTransferIsTooMany() {
        #expect(decide(header(id: "33333333"), active: ["11111111", "22222222"]) == .refuse(.tooMany))
        // One slot is still free with a single transfer running: that one is taken.
        #expect(decide(header(id: "33333333"), active: ["11111111"]) == .accept(have: 0, reuseExisting: false))
    }

    @Test func theSameIdTwiceIsBusy() {
        #expect(decide(header(id: "11111111"), active: ["11111111"]) == .refuse(.busy))
    }

    @Test func tooManyWinsOverBusy() {
        // Same order as the phone: the count is checked first.
        #expect(decide(header(id: "11111111"), active: ["11111111", "22222222"]) == .refuse(.tooMany))
    }

    // MARK: resume

    @Test(arguments: [
        (Int64(0), Int64(0)), (Int64(1), Int64(0)), (Int64(1_048_575), Int64(0)), (Int64(1_048_576), Int64(1_048_576)),
        (Int64(1_048_577), Int64(1_048_576)), (Int64(3_670_016), Int64(3_145_728)), (Int64(10_485_760), Int64(10_485_760)),
    ])
    func haveRoundsDownToWholeBlocks(length: Int64, expected: Int64) {
        #expect(decide(header(size: 10 * mib), existing: length) == .accept(have: expected, reuseExisting: true))
    }

    @Test func aPartialLongerThanTheFileIsThrownAway() {
        #expect(decide(header(size: 10 * mib), existing: 10 * mib + 1) == .accept(have: 0, reuseExisting: false))
        #expect(decide(header(size: 10 * mib), existing: 50 * mib) == .accept(have: 0, reuseExisting: false))
    }

    @Test func aPartialAsLongAsTheFileResumesAtItsLastWholeBlock() {
        #expect(decide(header(size: 10 * mib + 5), existing: 10 * mib + 5) == .accept(have: 10 * mib, reuseExisting: true))
    }

    @Test func noPartialStartsAtZero() {
        #expect(decide(header(), existing: nil) == .accept(have: 0, reuseExisting: false))
    }

    // MARK: free space on the .qpart's volume

    @Test func spaceOnTheSameVolumeIsSizeMinusHaveAndTheMargin() {
        let size = 100 * mib
        let need = size + margin
        #expect(decide(header(size: size), partial: .init(id: "A", free: need - 1)) == .refuse(.space))
        #expect(decide(header(size: size), partial: .init(id: "A", free: need)) == .accept(have: 0, reuseExisting: false))
    }

    @Test func aResumeNeedsOnlyWhatIsStillMissing() {
        let size = 100 * mib
        let have = 40 * mib
        let need = size - have + margin
        #expect(decide(header(size: size), existing: have, partial: .init(id: "A", free: need - 1)) == .refuse(.space))
        #expect(decide(header(size: size), existing: have, partial: .init(id: "A", free: need)) == .accept(have: have, reuseExisting: true))
    }

    @Test func theSameVolumeIsNotChargedTwice() {
        // Save folder and .qpart on one volume: only the first check applies, however small the destination figure says it is.
        let size = 100 * mib
        let d = decide(header(size: size), partial: .init(id: "A", free: size + margin), destination: .init(id: "A", free: 0))
        #expect(d == .accept(have: 0, reuseExisting: false))
    }

    // MARK: free space on another volume (the final rename becomes a copy)

    @Test func anotherVolumeNeedsTheWholeFileThereToo() {
        let size = 100 * mib
        let need = size + margin
        let partial = Rules.Volume(id: "A", free: .max / 2)
        #expect(decide(header(size: size), partial: partial, destination: .init(id: "B", free: need - 1)) == .refuse(.space))
        #expect(decide(header(size: size), partial: partial, destination: .init(id: "B", free: need)) == .accept(have: 0, reuseExisting: false))
    }

    @Test func anotherVolumeNeedsTheWholeSizeEvenWhenMostOfItIsAlreadyHere() {
        // 90 of 100 MiB are in the .qpart, but the copy to the other volume still writes all 100 there.
        let size = 100 * mib
        let partial = Rules.Volume(id: "A", free: .max / 2)
        let d = decide(header(size: size), existing: 90 * mib, partial: partial, destination: .init(id: "B", free: size + margin - 1))
        #expect(d == .refuse(.space))
    }

    @Test func theTwoVolumeChecksAreIndependent() {
        let size = 100 * mib
        // .qpart's volume too small, destination fine.
        #expect(decide(header(size: size), partial: .init(id: "A", free: size + margin - 1), destination: .init(id: "B", free: .max / 2)) == .refuse(.space))
        // both fine.
        #expect(decide(header(size: size), partial: .init(id: "A", free: size + margin), destination: .init(id: "B", free: size + margin)) == .accept(have: 0, reuseExisting: false))
    }

    @Test func anEmptyFileStillNeedsTheMargin() {
        #expect(decide(header(size: 0), partial: .init(id: "A", free: margin - 1)) == .refuse(.space))
        #expect(decide(header(size: 0), partial: .init(id: "A", free: margin)) == .accept(have: 0, reuseExisting: false))
    }

    // MARK: the constants the phone mirrors

    @Test func theConstantsMatchThePhone() {
        // Kotlin: QuicFileReceiver.BLOCK / SPACE_MARGIN / MAX_ACTIVE / STALE_MS (stage 2.3).
        #expect(Rules.block == 1_048_576)
        #expect(Rules.spaceMargin == 64 * 1_048_576)
        #expect(Rules.maxActive == 2)
        #expect(Rules.staleAge == 6 * 3600)
    }
}
