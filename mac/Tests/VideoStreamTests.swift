import Foundation
import Testing

/// The header of an encoded frame (QUIC plan, stage 3.4). The phone's Rust core writes it and runs the same file.
struct VideoStreamTests {
    private struct Section: Decodable {
        struct Picture: Decodable { var codec: String, width: Int, height: Int }
        struct Header: Decodable { var channel: String, frame_no: UInt32, pts_us: UInt64, length: Int, picture: Picture? }
        struct Expect: Decodable { var result: String, header: Header?, consumed: Int? }
        struct Case: Decodable { var name: String, kind: String, hex: String, expect: Expect? }
        struct Constants: Decodable { var max_frame_bytes: Int, key_request: String }
        var constants: Constants, cases: [Case]
    }
    private struct Document: Decodable { var video: Section }

    private static func section() throws -> Section {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("protocol-vectors/quic-control.json")
        return try JSONDecoder().decode(Document.self, from: Data(contentsOf: url)).video
    }

    private static func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }
    }

    @Test func everyVectorIsReadTheWayThePhoneWroteIt() throws {
        let cases = try Self.section().cases.filter { $0.kind == "decode" }
        #expect(cases.count == 23)
        for c in cases {
            let expect = try #require(c.expect), raw = Self.bytes(c.hex), got = VideoStream.decode(raw)
            switch expect.result {
            case "needMore": #expect(got == .needMore, "\(c.name)")
            case "invalid": #expect(got == .invalid, "\(c.name)")
            default:
                let h = try #require(expect.header), consumed = try #require(expect.consumed)
                let picture = try h.picture.map { VideoFrame.Picture(codec: try #require(VideoCodec(rawValue: $0.codec)), width: $0.width, height: $0.height) }
                let header = VideoStream.Header(channel: h.channel == "camera" ? .camera : .screen, number: h.frame_no, ptsUs: h.pts_us,
                                                length: h.length, picture: picture)
                #expect(got == .header(header, consumed: consumed), "\(c.name)")
                // However the bytes are cut, a header is either not there yet or the same.
                for end in 0 ..< consumed { #expect(VideoStream.decode(Array(raw.prefix(end))) == .needMore, "\(c.name) cut at \(end)") }
            }
        }
    }

    @Test func theSharedConstantsMatch() throws {
        let constants = try Self.section().constants
        #expect(constants.max_frame_bytes == VideoStream.maxFrameBytes)
        #expect(constants.key_request == VideoStream.keyRequest)
    }
}

/// The order of the frames, and when a key frame is asked for.
struct VideoReceiverTests {
    private func frame(_ number: UInt32, key: Bool = false, bytes: Int = 1, width: Int = 1080) -> VideoFrame {
        VideoFrame(number: number, ptsUs: UInt64(number), picture: key ? .init(codec: .h264, width: width, height: 2340) : nil, data: Data(count: bytes))
    }

    private func numbers(_ outputs: [VideoReceiver.Output]) -> [UInt32] {
        outputs.compactMap { if case let .show(frame) = $0 { frame.number } else { nil } }
    }

    @Test func inOrderEveryFrameIsShownAtOnceAndNothingIsAskedFor() {
        var r = VideoReceiver()
        for i in 0 ..< 200 as Range<UInt32> {
            #expect(numbers(r.arrived(frame(i, key: i == 0), nowMs: Int64(i) * 16)) == [i])
            #expect(r.nextDeadlineMs == nil)
        }
        #expect(r.late == 0 && r.asked == 0 && r.arrived == 200)
    }

    @Test func aFrameThatOvertakesAnotherWaitsForIt() {
        var r = VideoReceiver()
        _ = r.arrived(frame(0, key: true), nowMs: 0)
        #expect(r.arrived(frame(2), nowMs: 10).isEmpty)
        #expect(r.arrived(frame(3), nowMs: 12).isEmpty)
        #expect(r.nextDeadlineMs == 110)
        #expect(numbers(r.arrived(frame(1), nowMs: 30)) == [1, 2, 3])
        #expect(r.nextDeadlineMs == nil && r.asked == 0)
    }

    @Test func aSmallFrameAheadOfTheFirstKeyFrameIsKept() {
        var r = VideoReceiver()
        #expect(r.arrived(frame(1), nowMs: 0).isEmpty)
        #expect(numbers(r.arrived(frame(0, key: true), nowMs: 5)) == [0, 1])
    }

    @Test func aGapThatStaysAsksForAKeyFrameAndAgainUntilOneComes() {
        var r = VideoReceiver()
        _ = r.arrived(frame(0, key: true), nowMs: 0)
        _ = r.arrived(frame(2), nowMs: 10)
        #expect(r.tick(nowMs: 109).isEmpty)
        #expect(r.tick(nowMs: 110) == [.askForKey])
        #expect(r.nextDeadlineMs == 610)
        _ = r.arrived(frame(3), nowMs: 120)
        #expect(r.tick(nowMs: 609).isEmpty)
        #expect(r.tick(nowMs: 610) == [.askForKey])
        #expect(numbers(r.arrived(frame(4, key: true), nowMs: 640)) == [4])
        #expect(r.nextDeadlineMs == nil && r.tick(nowMs: 5000).isEmpty)
        #expect(numbers(r.arrived(frame(5), nowMs: 650)) == [5])
        #expect(r.arrived(frame(1), nowMs: 660).isEmpty && r.late == 1)
    }

    @Test func theMissingFrameStillCountsWhenItComesAfterTheQuestion() {
        var r = VideoReceiver()
        _ = r.arrived(frame(0, key: true), nowMs: 0)
        _ = r.arrived(frame(2), nowMs: 10)
        #expect(r.tick(nowMs: 110) == [.askForKey])
        #expect(numbers(r.arrived(frame(1), nowMs: 150)) == [1, 2])
        #expect(r.nextDeadlineMs == nil)
    }

    @Test func aKeyFrameJumpsOverWhatIsMissingAndKeepsWhatFollowsIt() {
        var r = VideoReceiver()
        _ = r.arrived(frame(0, key: true), nowMs: 0)
        for late in [2, 3, 6, 8] as [UInt32] { _ = r.arrived(frame(late), nowMs: 10) }
        #expect(numbers(r.arrived(frame(5, key: true), nowMs: 20)) == [5, 6])
        #expect(r.nextDeadlineMs == 120, "7 is missing since now")
        #expect(numbers(r.arrived(frame(7), nowMs: 30)) == [7, 8])
        #expect(r.nextDeadlineMs == nil)
    }

    @Test func sizesMayChangeOneRightAfterTheOther() {
        var r = VideoReceiver()
        for (i, width) in [1080, 2340, 1080].enumerated() {
            #expect(r.arrived(frame(UInt32(i), key: true, width: width), nowMs: 0) == [.show(frame(UInt32(i), key: true, width: width))])
        }
    }

    @Test func tooMuchBehindAGapIsThrownAwayAndAKeyFrameAskedForAtOnce() {
        for (count, bytes) in [(VideoReceiver.maxWaiting + 1, 1), (3, VideoReceiver.maxWaitingBytes / 2)] {
            var r = VideoReceiver()
            _ = r.arrived(frame(0, key: true), nowMs: 0)
            var last: [VideoReceiver.Output] = []
            for i in 0 ..< count { last = r.arrived(frame(UInt32(2 + i), bytes: bytes), nowMs: 10) }
            #expect(last == [.askForKey])
            #expect(r.tick(nowMs: 510) == [.askForKey], "asked again, though nothing waits any more")
            #expect(numbers(r.arrived(frame(500, key: true), nowMs: 600)) == [500])
            #expect(numbers(r.arrived(frame(501), nowMs: 610)) == [501])
        }
    }

    @Test func theNumbersWrapAround() {
        var r = VideoReceiver()
        _ = r.arrived(frame(.max - 1, key: true), nowMs: 0)
        #expect(r.arrived(frame(0), nowMs: 1).isEmpty)
        #expect(numbers(r.arrived(frame(.max), nowMs: 2)) == [.max, 0])
        #expect(numbers(r.arrived(frame(1), nowMs: 3)) == [1])
        #expect(r.arrived(frame(.max), nowMs: 4).isEmpty && r.late == 1)
    }
}

struct VideoMeterTests {
    private final class Box: @unchecked Sendable {
        var now: UInt64 = 1_000_000_000, lines: [String] = []
    }

    @Test func itCountsWhatIsMissingAndMeasuresAboveTheSmallestDelay() {
        let box = Box(), meter = VideoMeter(nowNs: { box.now }, log: { box.lines.append($0) })
        // The phone's clock is 5 s behind; the frames need 10 ms, every tenth 30 ms. Number 50 never comes.
        for i in 0 ..< 100 as Range<UInt32> where i != 50 {
            let sent = 1_000_000 + UInt64(i) * 16_667
            box.now = (sent + 5_000_000 + (i % 10 == 9 ? 30_000 : 10_000)) * 1000
            meter.shown(VideoFrame(number: i, ptsUs: sent, picture: i == 0 ? .init(codec: .h264, width: 1080, height: 2340) : nil, data: Data(count: 1000)))
        }
        meter.report(late: 0, asked: 1)
        #expect(box.lines.first == "VIDEO now h264 1080x2340, 0 ms after the last frame")
        #expect(box.lines.last?.hasPrefix("VIDEO STATS shown=99 missing=1 late=0 asked=1 keys=1 ") == true, "\(box.lines)")
        #expect(box.lines.last?.hasSuffix("median=0.0 p95=20.0 p99=20.0 max=20.0 stop=37") == true, "\(box.lines)")
    }

    @Test func aRecordBeginsWithAKeyFrameAndEndsByItself() throws {
        let box = Box(), meter = VideoMeter(nowNs: { box.now }, log: { box.lines.append($0) })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        meter.record(seconds: 1, to: url)
        for i in 0 ..< 200 as Range<UInt32> {
            box.now += 16_667_000
            meter.shown(VideoFrame(number: i, ptsUs: 0, picture: i == 10 ? .init(codec: .h264, width: 2, height: 2) : nil, data: Data([UInt8(i)])))
        }
        let written = try Data(contentsOf: url)
        #expect(written.first == 10 && (60 ... 62).contains(written.count))
        #expect(box.lines.last == "RECORDED \(written.count) frames, written")
    }
}
