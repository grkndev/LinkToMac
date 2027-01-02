import Testing

@Suite("What the user is told about casting")
struct CastStatusTests {
    private func ended(_ end: QuicSession.End, from before: CastStatus = .asking(slow: false)) -> CastStatus { before.after(.ended(end)) }

    @Test func theWayToAnOpenSession() {
        #expect(CastStatus.idle.after(.requested) == .asking(slow: false))
        #expect(CastStatus.asking(slow: true).after(.accepted) == .connecting)
        #expect(CastStatus.connecting.after(.offered) == .connecting)
        #expect(CastStatus.connecting.after(.connected) == .live)
    }

    @Test func stoppingItYourselfNeedsNoExplanation() {
        #expect(ended(.localEnded, from: .live) == .idle)
        #expect(ended(.localEnded) == .idle)
    }

    @Test func aStopOnThePhoneIsNotALostConnection() {
        #expect(ended(.peerEnded, from: .live) == .ended("Stopped on your phone."))
        #expect(ended(.connectionLost, from: .live) == .ended("The connection to your phone was lost."))
        #expect(ended(.peerEnded, from: .connecting) == .ended("Your phone could not start sharing its screen."))
    }

    @Test func thePhoneMaySayWhyItEnded() {
        let live = CastStatus.live, end = QuicSession.State.ended(.peerEnded)
        #expect(live.after(end, because: .screenOff) == .ended("Your phone's screen went off."))
        #expect(live.after(end, because: .failed) == .ended("Your phone could not go on sharing its screen."))
        #expect(live.after(end, because: nil) == .ended("Stopped on your phone."))
        #expect(live.after(.ended(.localEnded), because: .screenOff) == .idle, "the user's own stop needs no reason")
        #expect(live.after(.ended(.connectionLost), because: .screenOff) == .ended("The connection to your phone was lost."))
    }

    @Test func aNoAndSilenceReadDifferently() {
        #expect(ended(.peerRejected(.denied)) == .ended("Declined on your phone."))
        #expect(ended(.peerRejected(.timeout)) == .ended("Nobody answered on your phone."))
        #expect(ended(.acceptTimeout) == ended(.peerRejected(.timeout)))
    }

    @Test func anOldPhoneIsToldToUpdateAndAFarOneToComeCloser() {
        #expect(ended(.peerRejected(.unsupported)) == .tooOld)
        #expect(ended(.peerRejected(.relay)) == .notReachable)
    }

    /// Nothing ends without a word except what the user did themself, and nothing that is over still offers a Stop.
    @Test func everyOtherEndingHasASentence() {
        let ends: [QuicSession.End] = [.peerEnded, .acceptTimeout, .offerTimeout, .idleTimeout, .connectionLost, .listenerFailed, .linkLost]
            + [QuicRejectReason.relay, .busy, .denied, .unsupported, .timeout].map { .peerRejected($0) }
        for end in ends {
            let status = ended(end)
            #expect(status.line?.hasSuffix(".") == true, "\(end)")
            #expect(!status.isRunning, "\(end)")
        }
    }
}
