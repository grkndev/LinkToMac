import Foundation
import Testing

/// Resume across the WebSocket and QUIC paths (plan stage 2.7): runs the `cross_resume` section of `protocol-vectors/quic-control.json`; the
/// phone's `CrossResumeVectorTest` runs the same file. Also pins what no vector can: the two constants are the app's own.
@Suite struct CrossResumeTests {
    private func doc() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("protocol-vectors/quic-control.json")
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
    }

    private func cases() throws -> [[String: Any]] {
        ((try doc())["cross_resume"] as? [String: Any])?["cases"] as? [[String: Any]] ?? []
    }

    private func int(_ c: [String: Any], _ key: String) -> Int64 {
        (c[key] as? Int64) ?? (c[key] as? Int).map(Int64.init) ?? -1
    }

    @Test func theVectorFileHasTheCasesThisSuiteRuns() throws {
        #expect(try cases().count == 23)
        #expect(try cases().contains { $0["kind"] as? String == "quic_to_ws" })
        #expect(try cases().contains { $0["kind"] as? String == "ws_to_quic" })
    }

    @Test func crossResumeVectors() throws {
        for c in try cases() {
            let name = c["name"] as? String ?? "?"
            switch c["kind"] as? String {
            case "quic_to_ws":
                let length = int(c, "length")
                #expect(CrossResume.quicHave(length: length) == int(c, "expect_quic_have"), "\(name)")
                #expect(Int64(CrossResume.chunks(fromQuicLength: length)) == int(c, "expect_ws_chunks"), "\(name)")
            case "ws_to_quic":
                let chunks = Int(int(c, "chunks"))
                #expect(CrossResume.bytes(fromChunks: chunks) == int(c, "expect_bytes"), "\(name)")
                #expect(CrossResume.quicHave(fromChunks: chunks) == int(c, "expect_quic_have"), "\(name)")
            default:
                Issue.record("unknown kind in \(name)")
            }
        }
    }

    @Test func theConstantsAreTheOnesTheTwoPathsReallyUseAndTheFileSays() throws {
        #expect(CrossResume.chunkBytes == Int64(FileFrame.chunkRawBytes))
        #expect(CrossResume.quicBlock == QuicFileReceiverRules.block)
        let values = ((try doc())["constants"] as? [String: Any])?["values"] as? [String: Any] ?? [:]
        #expect(values["ws_chunk_bytes"] as? Int == Int(CrossResume.chunkBytes))
        #expect(values["quic_block_bytes"] as? Int == Int(CrossResume.quicBlock))
    }

    @Test func nothingIsEverNegativeOrBeyondWhatWasGiven() {
        #expect(CrossResume.bytes(fromChunks: -3) == 0)
        #expect(CrossResume.quicHave(length: -1) == 0)
        for length in stride(from: Int64(0), through: 5_000_000, by: 7_919) {
            let chunks = CrossResume.chunks(fromQuicLength: length)
            #expect(CrossResume.bytes(fromChunks: chunks) <= CrossResume.quicHave(length: length))
            #expect(CrossResume.quicHave(length: length) <= length)
        }
    }
}
