import Foundation
import Testing

/// Which path a file takes (plan stage 2.1, Faz 2): runs the `transport` section of `protocol-vectors/quic-control.json`; the phone's
/// `FileTransportChoiceVectorTest` runs the same file. Also pins what no vector can: the WebSocket size limit is ONE number on both sides.
@Suite struct FileTransportChoiceTests {
    private func doc() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // mac
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("protocol-vectors/quic-control.json")
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
    }

    private func cases() throws -> [[String: Any]] {
        ((try doc())["transport"] as? [String: Any])?["cases"] as? [[String: Any]] ?? []
    }

    private func name(_ c: [String: Any]) -> String { c["name"] as? String ?? "?" }

    private func choice(_ c: [String: Any]) -> FileTransportChoice {
        let link: FileTransportChoice.Link = (c["link"] as? String) == "lan" ? .lan : .relay
        let caps = Set((c["caps"] as? [String]) ?? [])
        let size = c["size"] as? Int64 ?? (c["size"] as? Int).map(Int64.init)
        return FileTransportChoice.choose(link: link, peerCaps: caps, size: size, isClipboardImage: c["clipboard"] as? Bool ?? false)
    }

    private func word(_ s: String?) -> FileTransportChoice? {
        switch s {
        case "quic": return .quic
        case "ws": return .ws
        case "waitForLan": return .waitForLan
        case "tooLarge": return .tooLarge
        default: return nil
        }
    }

    @Test func theVectorFileHasTheCasesThisSuiteRuns() throws {
        #expect(try cases().count == 72)
    }

    @Test func transportVectors() throws {
        for c in try cases() {
            #expect(choice(c) == word(c["expect"] as? String), "\(name(c))")
        }
    }

    /// 2 links x 3 capability sets x 6 sizes x 2 kinds: none may be missing and none may be doubled (a skipped combination is an unpinned behaviour).
    @Test func theVectorsAreTheFullCrossProduct() throws {
        var seen: [String] = []
        for c in try cases() {
            let caps = ((c["caps"] as? [String]) ?? []).joined(separator: "+")
            let size = (c["size"] is NSNull || c["size"] == nil) ? "null" : "\(c["size"] as? Int ?? -999)"
            let clip = (c["clipboard"] as? Bool ?? false) ? "1" : "0"
            seen.append("\(c["link"] as? String ?? "?")|\(caps)|\(size)|\(clip)")
        }
        let limit = 1_073_741_824
        var want = Set<String>()
        for link in ["lan", "relay"] {
            for caps in ["q1", "", "q2"] {
                for size in ["null", "0", "1", "\(limit)", "\(limit + 1)", "\(10 * limit)"] {
                    for clip in ["0", "1"] { want.insert("\(link)|\(caps)|\(size)|\(clip)") }
                }
            }
        }
        #expect(want.count == 72)
        #expect(seen.count == 72, "a combination is doubled or missing")
        #expect(Set(seen) == want)
    }

    @Test func theWebSocketLimitIsOneNumberOnBothSides() throws {
        let values = ((try doc())["constants"] as? [String: Any])?["values"] as? [String: Any]
        #expect(values?["ws_file_limit_bytes"] as? Int == FileFrame.maxTransferBytes)
        #expect(FileFrame.maxTransferBytes == 1_073_741_824)
    }

    @Test func theExactEdgeIsTheLimitItselfAndOneByteMore() {
        let limit = Int64(FileFrame.maxTransferBytes)
        for caps in [Set<String>(), ["q1"]] {
            #expect(FileTransportChoice.choose(link: .relay, peerCaps: caps, size: limit, isClipboardImage: false) == .ws)
        }
        #expect(FileTransportChoice.choose(link: .relay, peerCaps: ["q1"], size: limit + 1, isClipboardImage: false) == .waitForLan)
        #expect(FileTransportChoice.choose(link: .relay, peerCaps: [], size: limit + 1, isClipboardImage: false) == .tooLarge)
        #expect(FileTransportChoice.choose(link: .lan, peerCaps: [], size: limit + 1, isClipboardImage: false) == .tooLarge)
        #expect(FileTransportChoice.choose(link: .lan, peerCaps: ["q1"], size: limit + 1, isClipboardImage: false) == .quic)
    }

    @Test func aNegativeSizeIsAnUnknownSize() {
        for link in [FileTransportChoice.Link.lan, .relay] {
            for caps in [Set<String>(), ["q1"]] {
                #expect(FileTransportChoice.choose(link: link, peerCaps: caps, size: -1, isClipboardImage: false)
                        == FileTransportChoice.choose(link: link, peerCaps: caps, size: nil, isClipboardImage: false))
            }
        }
    }

    @Test func aClipboardImageNeverLeavesTheWebSocketPath() {
        for link in [FileTransportChoice.Link.lan, .relay] {
            for size in [nil, 0, 700_000, Int64(FileFrame.maxTransferBytes) + 1] as [Int64?] {
                #expect(FileTransportChoice.choose(link: link, peerCaps: ["q1"], size: size, isClipboardImage: true) == .ws)
            }
        }
    }

    // MARK: which link is in use (stage 2.7)

    @Test func withOneLinkUpThatLinkIsUsed() {
        var links = PhoneLinks()
        #expect(links.active == .relay, "neither: nothing to route on, the relay is the default")
        links.lanReported(true)
        #expect(links.active == .lan)
        links.lanReported(false)
        links.relayReported(online: true)
        #expect(links.active == .relay)
    }

    @Test func aPhoneThatMovedToTheRelayHasLeftTheLanWhateverTheLanSocketStillSays() {
        var links = PhoneLinks()
        links.lanReported(true)
        links.relayReported(online: true)   // the Wi-Fi vanished; the LAN socket has not timed out yet
        #expect(links.lanConnected && links.active == .relay)
        #expect(FileTransportChoice.choose(link: links.active, peerCaps: ["q1"], size: 10_000_000, isClipboardImage: false) == .ws)
        #expect(FileTransportChoice.choose(link: links.active, peerCaps: ["q1"], size: Int64(FileFrame.maxTransferBytes) + 1, isClipboardImage: false) == .waitForLan)
    }

    @Test func aPhoneThatCameBackToTheLanIsNotSentToAStaleRelay() {
        var links = PhoneLinks()
        links.relayReported(online: true)
        links.lanReported(true)   // mobile data vanished without a goodbye: the relay still says online for up to 100 s
        #expect(links.relayOnline && links.active == .lan)
        #expect(FileTransportChoice.choose(link: links.active, peerCaps: ["q1"], size: 10_000_000, isClipboardImage: false) == .quic)
        links.relayReported(online: false)   // the relay noticed at last
        #expect(links.active == .lan)
    }

    @Test func everyJoinIsFreshNewsAlsoOnALinkThatAlreadyLookedUp() {
        var links = PhoneLinks()
        links.relayReported(online: true)
        links.lanReported(true)
        links.relayReported(online: true)   // back on the relay, replacing its own stale socket there; the LAN socket is the stale one now
        #expect(links.active == .relay)
        links.lanReported(true)             // re-authenticated on the LAN, replacing its stale socket there
        #expect(links.active == .lan)
    }

    @Test func losingALinkIsNoReasonToPreferTheOther() {
        var links = PhoneLinks()
        links.lanReported(true)
        links.relayReported(online: true)
        links.lanReported(false)
        #expect(links.active == .relay)
        links.relayReported(online: false)
        links.lanReported(true)
        links.relayReported(online: false)
        #expect(links.active == .lan)
    }

    @Test func theLogWordsAreFixedSentencesWithNothingAboutTheFile() {
        #expect(FileTransportChoice.quic.logWord == "quic")
        #expect(FileTransportChoice.ws.logWord == "ws")
        #expect(FileTransportChoice.waitForLan.logWord == "wait-for-lan")
        #expect(FileTransportChoice.tooLarge.logWord == "too-large")
    }

    /// Between the LAN link dropping and the relay taking over the phone's capabilities are unknown (stage 2.8).
    @Test func inTheGapBetweenTheLinksABigFileWaitsAndASmallOneDoesNot() {
        let limit = Int64(FileFrame.maxTransferBytes)
        var caps = PeerCaps()
        func rule(_ size: Int64) -> FileTransportChoice {
            FileTransportChoice.choose(link: .relay, peerCaps: caps.caps, size: size, isClipboardImage: false).orWait(peerSpokeQuic: caps.lastSpokeQuic)
        }
        #expect(rule(limit + 1) == .tooLarge, "a phone that never spoke QUIC")
        caps.applyStat(["caps": ["q1"]])
        caps.linksChanged(relayOnline: false, lanConnected: false)
        #expect(caps.caps.isEmpty)
        #expect(rule(limit + 1) == .waitForLan)
        #expect(rule(limit) == .ws)
        #expect(!caps.quicAvailable(onLan: true), "the LAN link alone, before the phone's caps, resumes nothing")
        caps.applyStat(["caps": ["q1"]])
        #expect(caps.quicAvailable(onLan: true))
        caps.applyStat(["caps": [String]()])
        #expect(rule(limit + 1) == .tooLarge, "it said it cannot any more")
    }
}
