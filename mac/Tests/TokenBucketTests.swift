import Testing

/// The byte-rate bucket of the Mac -> phone file stream (stage 2.5, ported from the Faz 0 spike). The clock is a parameter, so nothing waits.
@Suite struct TokenBucketTests {
    private let second: UInt64 = 1_000_000_000

    @Test func unlimitedAdmitsEverythingAtOnce() {
        var bucket = TokenBucket(rate: 0, burst: 100, nowNs: 0)
        #expect(bucket.take(1_000_000, nowNs: 0) == 0)
        #expect(bucket.take(1_000_000, nowNs: 0) == 0)
    }

    @Test func theBurstIsAvailableAtOnceThenItWaitsForTheRate() {
        var bucket = TokenBucket(rate: 1000, burst: 100, nowNs: 0)
        #expect(bucket.take(100, nowNs: 0) == 0)                     // the burst
        #expect(bucket.take(100, nowNs: 0) == 100_000_000)           // empty: 100 bytes at 1000 B/s = 100 ms
        #expect(bucket.take(100, nowNs: 100_000_000) == 0)           // after that wait it is admitted
    }

    @Test func aWaitTakesNothingSoAskingAgainIsNotCharged() {
        var bucket = TokenBucket(rate: 1000, burst: 100, nowNs: 0)
        _ = bucket.take(100, nowNs: 0)
        let first = bucket.take(100, nowNs: 0)
        let second = bucket.take(100, nowNs: 0)
        #expect(first == second)
    }

    @Test func theBucketNeverHoldsMoreThanItsBurst() {
        var bucket = TokenBucket(rate: 1000, burst: 100, nowNs: 0)
        #expect(bucket.take(100, nowNs: 0) == 0)
        #expect(bucket.take(100, nowNs: 3600 * second) == 0)         // an hour later: one burst, not an hour's worth
        #expect(bucket.take(100, nowNs: 3600 * second) > 0)
    }

    @Test func aRequestLargerThanTheBurstIsAdmittedWhenFullAndChargedInFull() {
        var bucket = TokenBucket(rate: 1000, burst: 100, nowNs: 0)
        #expect(bucket.take(1000, nowNs: 0) == 0)                    // full bucket: admitted, balance goes to -900
        // 900 owed + 100 needed = 1000 bytes at 1000 B/s: the long-run rate stays exact.
        #expect(bucket.take(100, nowNs: 0) == second)
    }

    @Test func changingTheRateCreditsWhatWasEarnedAtTheOldRateFirst() {
        var bucket = TokenBucket(rate: 1000, burst: 1000, nowNs: 0)
        _ = bucket.take(1000, nowNs: 0)                              // empty
        bucket.setRate(10, nowNs: second / 2)                        // 0.5 s at 1000 B/s earned 500 tokens before the change
        #expect(bucket.take(500, nowNs: second / 2) == 0)
        #expect(bucket.take(10, nowNs: second / 2) == second)        // then it is 10 B/s: 10 bytes take a second
    }

    @Test func settingTheRateToZeroMeansUnlimitedAndBackAgainLimits() {
        var bucket = TokenBucket(rate: 1000, burst: 100, nowNs: 0)
        _ = bucket.take(100, nowNs: 0)
        bucket.setRate(0, nowNs: 0)
        #expect(bucket.take(1_000_000, nowNs: 0) == 0)
        bucket.setRate(1000, nowNs: 0)
        #expect(bucket.take(100, nowNs: 0) > 0)                      // the earlier burst is gone: it waits again
    }

    @Test func aClockThatDoesNotMoveForwardAddsNothing() {
        var bucket = TokenBucket(rate: 1000, burst: 100, nowNs: 1_000)
        _ = bucket.take(100, nowNs: 1_000)
        #expect(bucket.take(100, nowNs: 500) > 0)                    // an earlier timestamp earns nothing
    }
}
