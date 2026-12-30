import Testing

/// A phone that vanished without a goodbye (plan stage 2.11). The phone's `LanDoubtTest` pins the same rule.
struct LanDoubtTests {
    private let mib: Int64 = 1 << 20

    @Test func aPhoneThatDoesNotAnswerIsWaitedForHoweverOftenItHappens() {
        var doubt = LanDoubt()
        for _ in 0..<50 {
            let waits = doubt.mayWait(id: "a", reached: 0, answered: false)
            #expect(waits)
        }
    }

    /// The verdicts of a series of rounds for one file.
    private func verdicts(_ rounds: [(Int64, Bool)]) -> [Bool] {
        var doubt = LanDoubt()
        return rounds.map { doubt.mayWait(id: "a", reached: $0.0, answered: $0.1) }
    }

    @Test func aPhoneThatAnswersIsTriedAgainButNotForEver() {
        #expect(verdicts([(5 * mib, true), (5 * mib, true), (5 * mib, true), (5 * mib, true)]) == [true, true, false, true])
    }

    @Test func progressStartsTheCountAgainAndOneByteLessDoesNot() {
        #expect(verdicts([(0, true), (mib - 1, true), (mib - 1, true)]) == [true, true, false])
        #expect(verdicts([(0, true), (0, true), (mib, true), (mib, true), (mib, true)]) == [true, true, true, true, false])
    }

    @Test func anAbsenceInBetweenClearsTheCount() {
        #expect(verdicts([(0, true), (0, true), (0, false), (0, true), (0, true), (0, true)]) == [true, true, true, true, true, false])
    }

    @Test func filesAreCountedApart() {
        var doubt = LanDoubt()
        _ = doubt.mayWait(id: "a", reached: 0, answered: true)
        _ = doubt.mayWait(id: "a", reached: 0, answered: true)
        let other = doubt.mayWait(id: "b", reached: 0, answered: true)
        let first = doubt.mayWait(id: "a", reached: 0, answered: true)
        #expect(other && !first)
    }

    @Test func theNumbersMatchThePhone() {
        #expect(LanDoubt.maxStrikes == 3)
        #expect(LanDoubt.minProgress == 1 << 20)
        #expect(LanDoubt.answerTimeout == 10)
    }
}
