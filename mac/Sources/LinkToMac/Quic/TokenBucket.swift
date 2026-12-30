import Foundation

/// Token bucket in bytes: `rate` bytes/second, capacity `burst`. `take` admits `n` bytes now (returning 0) or returns how many nanoseconds to
/// wait (taking nothing). A request larger than the bucket can ever hold is admitted once the bucket is full and charged in full (the balance
/// goes negative), so the long-run rate stays exact. `rate <= 0` means unlimited.
///
/// Stage 2.5 / plan 0.7: the Mac -> phone file stream goes through one of these, and its rate can change WHILE it runs (`setRate`), because
/// the rate is driven by the delay-based controller (`DelayRateController`, Faz 6.1) rather than being a fixed share. Pure Foundation: the
/// caller passes the clock, so the arithmetic is tested without waiting. Ported from the Faz 0 spike (`archive/quic-faz0`).
struct TokenBucket: Sendable {
    private(set) var rate: Double
    let burst: Double
    private var tokens: Double
    private var lastNs: UInt64

    init(rate: Double, burst: Int, nowNs: UInt64) {
        self.rate = rate
        self.burst = Double(burst)
        tokens = Double(burst)
        lastNs = nowNs
    }

    /// Changes the rate. Tokens earned so far are credited at the OLD rate first, so a change never rewrites the past; `newRate <= 0` means
    /// unlimited, as in `init`.
    mutating func setRate(_ newRate: Double, nowNs: UInt64) {
        if rate > 0, nowNs > lastNs { tokens = min(burst, tokens + Double(nowNs - lastNs) / 1e9 * rate) }
        if nowNs > lastNs { lastNs = nowNs }
        rate = newRate
    }

    mutating func take(_ bytes: Int, nowNs: UInt64) -> UInt64 {
        guard rate > 0 else { return 0 }
        if nowNs > lastNs {
            tokens = min(burst, tokens + Double(nowNs - lastNs) / 1e9 * rate)
            lastNs = nowNs
        }
        let need = min(Double(bytes), burst)
        if tokens >= need {
            tokens -= Double(bytes)
            return 0
        }
        return UInt64(((need - tokens) / rate * 1e9).rounded(.up))
    }
}
