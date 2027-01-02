import Testing

@Suite("The menu-bar progress ring")
struct TransferRingTests {
    private func batch(_ done: Int, of total: Int) -> BatchProgress {
        BatchProgress(currentName: "a.bin", currentDone: 0, currentTotal: 0, index: 1, count: 2, doneBytes: done, totalBytes: total)
    }

    @Test func nothingInFlightMeansTheNormalIcon() {
        #expect(TransferRing(outgoing: nil, incoming: nil) == nil)
    }

    @Test func sendingShowsTheWholeBatchNotTheFileInFlight() {
        var b = batch(300, of: 1000)
        b.currentDone = 90; b.currentTotal = 100
        let ring = TransferRing(outgoing: b, incoming: nil)
        #expect(ring?.direction == .sending)
        #expect(ring?.percent == 30)
    }

    @Test func aBatchThatHasNotStartedIsAnEmptyRing() {
        let ring = TransferRing(outgoing: .starting(name: "a.bin"), incoming: nil)
        #expect(ring?.direction == .sending)
        #expect(ring?.percent == 0)
    }

    @Test func receivingCountsWhatHasArrived() {
        let ring = TransferRing(outgoing: nil, incoming: TransferProgress(name: "b.bin", done: 3, total: 4))
        #expect(ring?.direction == .receiving)
        #expect(ring?.percent == 75)
    }

    @Test func bothDirectionsShareOneRing() {
        let ring = TransferRing(outgoing: batch(400, of: 1000), incoming: TransferProgress(name: "b.bin", done: 80, total: 100))
        #expect(ring?.direction == .both)
        #expect(ring?.percent == 60)
    }

    /// The icon is redrawn only when the ring differs, so reports within one percent must compare equal.
    @Test func reportsWithinOnePercentAreTheSameRing() {
        #expect(TransferRing(outgoing: batch(4_201, of: 10_000), incoming: nil) == TransferRing(outgoing: batch(4_249, of: 10_000), incoming: nil))
        #expect(TransferRing(outgoing: batch(4_201, of: 10_000), incoming: nil) != TransferRing(outgoing: batch(4_301, of: 10_000), incoming: nil))
    }

    @Test func itNeverLeavesTheCircle() {
        #expect(TransferRing(outgoing: batch(1_200, of: 1_000), incoming: nil)?.percent == 100)
        #expect(TransferRing(outgoing: nil, incoming: TransferProgress(name: "b", done: 1, total: 0))?.percent == 0)
    }
}
