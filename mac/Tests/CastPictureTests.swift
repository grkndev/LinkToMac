import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox

/// Real H.264 and HEVC, made by this Mac's encoder and written the way the phone writes it: Annex-B, the parameter sets before every key frame.
enum TestVideo {
    /// `count` frames of a bright bar that moves over grey; every tenth is a key frame.
    static func frames(_ codec: VideoCodec, width: Int, height: Int, count: Int, black: Bool = false) throws -> [VideoFrame] {
        var session: VTCompressionSession?
        let type = codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        try #require(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: type, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &session) == noErr)
        let encoder = try #require(session)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let box = Box()
        for i in 0 ..< count {
            let key = i % 10 == 0
            let options = [kVTEncodeFrameOptionKey_ForceKeyFrame: key] as CFDictionary
            let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: try image(width, height, bar: i * 8 % height, black: black), presentationTimeStamp: CMTime(value: Int64(i), timescale: 60),
                                                         duration: .invalid, frameProperties: options, infoFlagsOut: nil) { _, _, sample in
                if let sample { box.add(VideoFrame(number: UInt32(i), ptsUs: UInt64(i) * 16_667,
                                                   picture: key ? .init(codec: codec, width: width, height: height) : nil, data: annexB(sample, codec, key))) }
            }
            try #require(status == noErr)
        }
        VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(encoder)
        return box.frames
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [VideoFrame] = []
        func add(_ frame: VideoFrame) { lock.withLock { items.append(frame) } }
        var frames: [VideoFrame] { lock.withLock { items.sorted { $0.number < $1.number } } }
    }

    private static func image(_ width: Int, _ height: Int, bar: Int, black: Bool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let image = try #require(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        let base = CVPixelBufferGetBaseAddress(image)!, row = CVPixelBufferGetBytesPerRow(image)
        for y in 0 ..< height { memset(base + y * row, black ? 0 : y >= bar && y < bar + height / 8 ? 235 : 90, width * 4) }
        CVPixelBufferUnlockBaseAddress(image, [])
        return image
    }

    private static func annexB(_ sample: CMSampleBuffer, _ codec: VideoCodec, _ key: Bool) -> Data {
        let start = Data([0, 0, 0, 1])
        var out = Data()
        if key, let format = CMSampleBufferGetFormatDescription(sample) {
            for i in 0 ..< (codec == .h264 ? 2 : 3) {
                var pointer: UnsafePointer<UInt8>?, size = 0
                if codec == .h264 {
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                } else {
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                }
                if let pointer { out += start + Data(bytes: pointer, count: size) }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return out }
        var bytes = Data(count: CMBlockBufferGetDataLength(block))
        bytes.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        var at = 0
        while at + 4 <= bytes.count {
            let length = bytes[at ..< at + 4].reduce(0) { $0 << 8 | Int($1) }
            out += start + bytes[(at + 4) ..< (at + 4 + length)]
            at += 4 + length
        }
        return out
    }
}

struct VideoUnitsTests {
    @Test(arguments: VideoCodec.allCases) func aRealStreamIsReadDescribedAndDecoded(_ codec: VideoCodec) throws {
        let frames = try TestVideo.frames(codec, width: 360, height: 780, count: 12)
        #expect(frames.count == 12)
        let first = VideoUnits.parse(frames[0].data, codec: codec)
        #expect(first.parameterSets.count == (codec == .h264 ? 2 : 3))
        let format = try #require(VideoUnits.format(first.parameterSets, codec: codec))
        let size = CMVideoFormatDescriptionGetDimensions(format)
        #expect(size.width == 360 && size.height == 780)
        var session: VTDecompressionSession?
        #expect(VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil,
                                             decompressionSessionOut: &session) == noErr)
        let decoder = try #require(session)
        nonisolated(unsafe) var decoded = 0
        for frame in frames {
            let parsed = VideoUnits.parse(frame.data, codec: codec)
            #expect(parsed.parameterSets.isEmpty == !frame.isKey)
            let sample = try #require(VideoUnits.sample(parsed.picture, format, ptsUs: frame.ptsUs))
            VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                if status == noErr, let image, CVPixelBufferGetWidth(image) == 360 { decoded += 1 }
            }
        }
        VTDecompressionSessionInvalidate(decoder)
        #expect(decoded == 12)
    }

    @Test(arguments: VideoCodec.allCases) func aStillIsTheKeyFrameAsAPicture(_ codec: VideoCodec) throws {
        let frames = try TestVideo.frames(codec, width: 360, height: 780, count: 2)
        let still = try #require(VideoUnits.still(frames[0]))
        #expect(still.width == 360 && still.height == 780)
        #expect(VideoUnits.still(frames[1]) == nil, "only a key frame stands by itself")
    }

    @Test func aSampleIsMarkedToBeShownAtOnce() throws {
        let frame = try TestVideo.frames(.h264, width: 320, height: 240, count: 1)[0], parsed = VideoUnits.parse(frame.data, codec: .h264)
        let format = try #require(VideoUnits.format(parsed.parameterSets, codec: .h264))
        let sample = try #require(VideoUnits.sample(parsed.picture, format, ptsUs: 5))
        let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])
        #expect(attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
    }

    @Test func unitsAreFoundBehindShortAndLongStartCodes() {
        let data = Data([0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 4, 0, 0, 3, 1, 5, 0, 0])
        let units = VideoUnits.units(in: data).map { Array(data[$0]) }
        #expect(units == [[0x67, 1, 2], [0x68, 3], [0x65, 4, 0, 0, 3, 1, 5]])
        #expect(VideoUnits.units(in: data.dropFirst(7)).count == 2, "also in a part of a larger buffer")
        let parsed = VideoUnits.parse(data, codec: .h264)
        #expect(parsed.parameterSets == [Data([0x67, 1, 2]), Data([0x68, 3])])
        #expect(parsed.picture == Data([0, 0, 0, 7, 0x65, 4, 0, 0, 3, 1, 5]))
    }

    @Test func nonsenseIsNoPictureAndNoCrash() {
        for data in [Data(), Data([0]), Data([0, 0, 1]), Data([0, 0, 0, 1]), Data(repeating: 0, count: 100), Data(repeating: 7, count: 100), Data([0, 0, 1, 0, 0, 1, 0, 0, 1])] {
            #expect(VideoUnits.parse(data, codec: .h264) == .init(parameterSets: [], picture: Data()))
        }
        #expect(VideoUnits.format([], codec: .h264) == nil)
        #expect(VideoUnits.format([Data([0x67]), Data([0x68])], codec: .h264) == nil)
        #expect(VideoUnits.format([Data([0x40, 1]), Data([0x42, 1]), Data([0x44, 1])], codec: .hevc) == nil)
        #expect(VideoUnits.still(VideoFrame(number: 0, ptsUs: 0, picture: .init(codec: .hevc, width: 2, height: 2), data: Data([0, 0, 1, 0x26, 9, 9]))) == nil)
    }
}

/// When a frame is shown, left out, and a key frame asked for.
struct CastPictureTests {
    private final class Fake: PictureRenderer, @unchecked Sendable {
        var hasFailed = false, isReady = true
        var shown: [Int64] = [], seconds: [Double] = [], atOnce = 0, resets = 0
        func show(_ sample: CMSampleBuffer) {
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            shown.append(time.value)
            seconds.append(time.seconds)
            let marks = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            if marks?.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true { atOnce += 1 }
        }
        func reset() { resets += 1; hasFailed = false }
        var onScreen: CVPixelBuffer?
        func displayed() -> CVPixelBuffer? { onScreen }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0, sizes: [String] = []
        var time = 100.0
        func ask() { lock.withLock { asked += 1 } }
        func size(_ w: Int, _ h: Int) { lock.withLock { sizes.append("\(w)x\(h)") } }
        var counts: (asked: Int, sizes: [String]) { lock.withLock { (asked, sizes) } }
    }

    private func make() -> (CastPicture, Fake, Log) {
        let fake = Fake(), log = Log(), picture = CastPicture(renderer: fake, now: { log.time })
        picture.onNeedsKey = { log.ask() }
        picture.onSize = { log.size($0, $1) }
        return (picture, fake, log)
    }

    /// Numbers of the frames that were shown.
    private func shown(_ fake: Fake) -> [Int64] { fake.shown.map { ($0 + 8_000) / 16_667 } }

    @Test func everythingFromTheFirstKeyFrameOnIsShown() throws {
        let (picture, fake, log) = make(), frames = try TestVideo.frames(.h264, width: 360, height: 780, count: 12)
        picture.show(frames[3])
        frames.forEach(picture.show)
        picture.settle()
        #expect(shown(fake) == Array(0 ..< 12))
        #expect(log.counts.asked == 1 && log.counts.sizes == ["360x780"], "\(log.counts)")
    }

    @Test func afterAFailureTheNextKeyFrameIsAskedForOnceAndAgainAfterHalfASecond() throws {
        let (picture, fake, log) = make(), frames = try TestVideo.frames(.h264, width: 360, height: 780, count: 12)
        frames[0 ..< 3].forEach(picture.show)
        picture.settle()
        fake.hasFailed = true
        frames[3 ..< 6].forEach(picture.show)
        picture.settle()
        #expect(fake.resets == 1 && shown(fake) == [0, 1, 2] && log.counts.asked == 1)
        log.time += 0.6
        frames[6 ..< 8].forEach(picture.show)
        picture.settle()
        #expect(log.counts.asked == 2)
        frames[10 ..< 12].forEach(picture.show)
        picture.settle()
        #expect(shown(fake) == [0, 1, 2, 10, 11] && log.counts.asked == 2 && log.counts.sizes.count == 1)
    }

    @Test func aRendererThatDoesNotKeepUpGetsNothingUntilTheNextWholeFrame() throws {
        let (picture, fake, log) = make(), frames = try TestVideo.frames(.h264, width: 360, height: 780, count: 12)
        frames[0 ..< 2].forEach(picture.show)
        picture.settle()
        fake.isReady = false
        picture.show(frames[2])
        picture.settle()
        fake.isReady = true
        frames[3...].forEach(picture.show)
        picture.settle()
        #expect(shown(fake) == [0, 1, 10, 11] && log.counts.asked == 1)
    }

    @Test func anotherSizeAndAnotherCodecAreTakenWithTheirKeyFrame() throws {
        let (picture, fake, log) = make()
        for (codec, w, h) in [(VideoCodec.h264, 360, 780), (.h264, 780, 360), (.hevc, 780, 360), (.h264, 360, 780)] {
            try TestVideo.frames(codec, width: w, height: h, count: 2).forEach(picture.show)
        }
        picture.settle()
        #expect(fake.shown.count == 8 && log.counts.asked == 0)
        #expect(log.counts.sizes == ["360x780", "780x360", "360x780"])
    }

    @Test func aStillComesWithTheNextKeyFrameAndNotAfterTheEnd() async throws {
        let (picture, _, log) = make(), frames = try TestVideo.frames(.h264, width: 360, height: 780, count: 12)
        frames[0 ..< 5].forEach(picture.show)
        async let still = withCheckedContinuation { done in picture.still { done.resume(returning: $0.map { "\($0.width)x\($0.height)" }) } }
        try await Task.sleep(for: .milliseconds(50))
        #expect(log.counts.asked == 1)
        frames[5...].forEach(picture.show)
        #expect(await still == "360x780")
        async let none = withCheckedContinuation { done in picture.still { done.resume(returning: $0 == nil) } }
        try await Task.sleep(for: .milliseconds(50))
        picture.restart()
        #expect(await none)
    }

    @Test func onceTheRefreshesAreKnownFramesNameTheirs() throws {
        let fake = Fake(), log = Log(), picture = CastPicture(renderer: fake, now: { log.time })
        let frames = try TestVideo.frames(.h264, width: 360, height: 780, count: 30)
        picture.refreshes(.init(refresh: 100, interval: 1 / 60))
        for frame in frames {
            picture.show(frame)
            picture.settle()
            log.time += 1.0 / 60
        }
        let times = fake.seconds.suffix(10)
        #expect(times.allSatisfy { $0 > 100 && $0 < 101 }, "the Mac's clock, not the phone's")
        #expect(zip(times, times.dropFirst()).allSatisfy { abs($1 - $0 - 1.0 / 60) < 1e-6 })
        #expect(fake.atOnce == 11, "until enough is known, and no longer")
    }

    private func isBlack(_ picture: CastPicture) async -> Bool? { await withCheckedContinuation { done in picture.isBlack { done.resume(returning: $0) } } }

    @Test func aLayerThatTellsIsBelieved() async throws {
        let (picture, fake, _) = make(), list = try TestVideo.frames(.h264, width: 360, height: 780, count: 2)
        #expect(await isBlack(picture) == nil, "nothing was shown yet")
        list.forEach(picture.show)
        fake.onScreen = VideoUnits.decoded(try TestVideo.frames(.h264, width: 360, height: 780, count: 1, black: true)[0])
        #expect(await isBlack(picture) == true)
        fake.onScreen = VideoUnits.decoded(list[0])
        #expect(await isBlack(picture) == false)
    }

    @Test(arguments: VideoCodec.allCases) func whereTheLayerDoesNotTellTheKeyFramesDo(_ codec: VideoCodec) async throws {
        let (picture, _, _) = make()
        let list = try TestVideo.frames(codec, width: 360, height: 780, count: 2), black = try TestVideo.frames(codec, width: 360, height: 780, count: 12, black: true)
        list.forEach(picture.show)
        #expect(await isBlack(picture) == nil, "it only now learns that the layer does not tell")
        black.forEach(picture.show)
        #expect(await isBlack(picture) == true)
        picture.show(VideoFrame(number: 99, ptsUs: 9_000_000, picture: nil, data: black[1].data + Data(repeating: 1, count: 9_000)))
        #expect(await isBlack(picture) == false, "so much is no change of a black picture")
        black.forEach(picture.show)
        list.forEach(picture.show)
        #expect(await isBlack(picture) == false)
        picture.restart()
        #expect(await isBlack(picture) == nil)
    }

    @Test func atRestAKeyFrameIsAskedForOnceIfTheLayerDoesNotTell() async throws {
        let (picture, fake, log) = make(), list = try TestVideo.frames(.h264, width: 360, height: 780, count: 2)
        let black = try TestVideo.frames(.h264, width: 360, height: 780, count: 2, black: true)
        func look(after seconds: Double) async -> Bool? {
            picture.settle()   // the frames are taken before the time goes on
            log.time += seconds
            return await isBlack(picture)
        }
        list.forEach(picture.show)
        #expect(await look(after: 0.5) == nil && log.counts.asked == 0, "frames may still come")
        #expect(await look(after: 1) == nil && log.counts.asked == 1)
        black.forEach(picture.show)   // the answer
        for _ in 0 ..< 5 { #expect(await look(after: 2) == true) }
        #expect(log.counts.asked == 1, "the same picture, known by now")
        picture.show(VideoFrame(number: 99, ptsUs: 9_000_000, picture: nil, data: black[1].data + Data(repeating: 1, count: 9_000)))
        #expect(await look(after: 2) == false && log.counts.asked == 2, "another picture at rest")
        fake.onScreen = VideoUnits.decoded(list[0])
        picture.restart()
        list.forEach(picture.show)
        #expect(await look(after: 5) == false && log.counts.asked == 2, "a layer that tells needs none")
    }

    @Test func anotherSessionBeginsAnew() throws {
        let (picture, fake, log) = make(), frames = try TestVideo.frames(.h264, width: 360, height: 780, count: 2)
        frames.forEach(picture.show)
        picture.restart()
        picture.show(frames[1])
        frames.forEach(picture.show)
        picture.settle()
        #expect(fake.shown.count == 4 && log.counts.sizes.count == 2, "the window of the next session needs the size again")
    }
}

/// Which refresh of the Mac's screen shows which frame.
struct FramePacerTests {
    private struct Shown { var pts, arrived, refresh: Double }
    private static let refresh = 1 / 59.97   // not quite what the phone calls sixty

    /// A link like the one measured: most frames 11 ms behind the quickest, one in twenty 27 and more. `pauses`: now and then nothing for 100 to 200 ms.
    private func arrivals(_ count: Int, fps: Double = 60, spread: Double = 0.55, pauses: Bool = false) -> [(pts: Double, arrived: Double)] {
        var state: UInt64 = 88172645463325252, last = 0.0, until = 0.0
        func chance() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return max(Double(state >> 11) / Double(1 << 53), 1e-9)
        }
        return (0 ..< count).map { i in
            let pts = (Double(i) * 120 / fps).rounded() / 120.003
            if pauses, chance() < 1 / 360 { until = pts + 0.1 + chance() / 10 }
            let late = 0.011 * exp(spread * sqrt(-2 * log(chance())) * cos(2 * .pi * chance()))
            last = max(last, until, pts + 0.01 + late)
            return (pts, last)
        }
    }

    private func run(_ frames: [(pts: Double, arrived: Double)], interval: Double = refresh) -> [Shown] {
        var pacer = FramePacer()
        return frames.compactMap { frame in
            // The grid is told anew with every refresh: another refresh of the same row each time.
            let grid = FramePacer.Grid(refresh: (frame.arrived / interval).rounded(.down) * interval, interval: interval)
            return pacer.refresh(pts: frame.pts, arrived: frame.arrived, grid: grid).map { Shown(pts: frame.pts, arrived: frame.arrived, refresh: $0) }
        }
    }

    /// Frames whose refresh the next one takes, a second.
    private func unseen(_ shown: [Shown]) -> Double {
        Double(zip(shown, shown.dropFirst()).filter { $1.refresh - $0.refresh < Self.refresh / 4 }.count) / (shown.last!.pts - shown.first!.pts)
    }

    @Test func framesThatArriveEvenlyEachGetARefreshOfTheirOwnForTenMinutes() {
        let shown = run(arrivals(36_000, spread: 0))
        #expect(shown.count > 35_900 && unseen(shown) < 0.1, "\(unseen(shown))")
        #expect(shown.allSatisfy { $0.refresh - $0.arrived < 0.04 })
    }

    @Test func unevenArrivalsAreShownEvenly() {
        let frames = arrivals(7200), shown = Array(run(frames).dropFirst(60))
        let atOnce = shown.map { Shown(pts: $0.pts, arrived: $0.arrived, refresh: (($0.arrived + FramePacer.lead) / Self.refresh).rounded(.up) * Self.refresh) }
        #expect(unseen(atOnce) > 8 && unseen(shown) < 1.5, "at once \(unseen(atOnce)), paced \(unseen(shown))")
        let added = zip(shown, atOnce).map { $0.refresh - $1.refresh }.reduce(0, +) / Double(shown.count)
        #expect(added < 0.025, "\(added)")
    }

    @Test func aFrameIsNeverMeantForBeforeItIsThereNorForBeforeTheOneBefore() {
        for shown in [run(arrivals(3600)), run(arrivals(3600, spread: 0.8, pauses: true))] {
            #expect(shown.allSatisfy { $0.refresh >= $0.arrived + FramePacer.lead - 1e-6 })
            #expect(zip(shown, shown.dropFirst()).allSatisfy { $1.refresh >= $0.refresh - 1e-6 })
        }
    }

    @Test func aLinkThatPausesDoesNotPutThePictureBehind() {
        // Calm, a pause of 200 ms in which everything piles up, and calm again.
        var frames = arrivals(1200, spread: 0.2)
        let from = frames[600].pts
        for i in frames.indices where frames[i].pts >= from && frames[i].arrived < from + 0.2 { frames[i].arrived = from + 0.2 }
        let shown = run(frames)
        func age(_ range: Range<Double>) -> Double { shown.filter { range.contains($0.pts) }.map { $0.refresh - $0.pts }.max()! }
        #expect(age(from + 0.3 ..< from + 2) < age(from - 2 ..< from) + 0.04, "\(age(from + 0.3 ..< from + 2))")
        let busy = run(arrivals(7200, spread: 0.7, pauses: true)), ages = busy.map { $0.refresh - $0.arrived }.sorted()
        #expect(ages[ages.count * 99 / 100] < FramePacer.mostWait + FramePacer.lead + 2 * Self.refresh)
    }

    @Test(arguments: [30.0, 60]) func aFrameStaysAsLongAsItShould(_ fps: Double) {
        let shown = run(arrivals(1800, fps: fps, spread: 0.3)).dropFirst(60), turns = 60 / fps
        let wrong = zip(shown, shown.dropFirst()).filter { abs(($1.refresh - $0.refresh) / Self.refresh - turns) > 0.25 }.count
        #expect(wrong <= shown.count / 100, "\(wrong) of \(shown.count)")
    }

    @Test func aScreenOfAHundredAndTwentyShowsEachFrameTwice() {
        let shown = run(arrivals(1800, spread: 0.3), interval: 1 / 120).dropFirst(60)
        let off = zip(shown, shown.dropFirst()).map { abs(($1.refresh - $0.refresh) * 120 - 2) }
        // A frame that comes late is off by one refresh, which here is half as long as on a screen of sixty: more of them may be.
        #expect(off.filter { $0 > 0.25 }.count <= shown.count / 25 && off.filter { $0 > 1.25 }.count <= shown.count / 500, "\(off.filter { $0 > 0.25 })")
    }

    @Test func littleIsKnownInTheBeginningSoTheFirstFramesAreNotHeldBack() {
        #expect(run(arrivals(11)).isEmpty && run(arrivals(12)).count == 1)
    }
}

/// An app that hides its screen arrives black; a dark one does not.
struct BlackPictureTests {
    /// A phone's screen in the format the decoder delivers: `content` below a status bar with white signs.
    private func screen(_ width: Int = 1080, _ height: Int = 2340, statusBar: Bool = true, _ content: (CGContext) -> Void = { _ in }) throws -> CVPixelBuffer {
        var drawn: CVPixelBuffer?, video: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &drawn)
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &video)
        let from = try #require(drawn), into = try #require(video)
        CVPixelBufferLockBaseAddress(from, [])
        let bitmap = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let context = try #require(CGContext(data: CVPixelBufferGetBaseAddress(from), width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: CVPixelBufferGetBytesPerRow(from), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmap))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        content(context)
        if statusBar {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 60, y: height - 70, width: 120, height: 36))
            context.fill(CGRect(x: width - 200, y: height - 70, width: 140, height: 36))
            context.fill(CGRect(x: width / 2 - 200, y: 20, width: 400, height: 12))
        }
        CVPixelBufferUnlockBaseAddress(from, [])
        var transfer: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        let session = try #require(transfer)
        #expect(VTPixelTransferSessionTransferImage(session, from: from, to: into) == noErr)
        return into
    }

    @Test func aHiddenAppIsBlackBelowAndroidsOwnBars() throws {
        let black = BlackPicture()
        #expect(black.judge(try screen()) == true)
        #expect(black.judge(try screen(2340, 1080)) == true)
        #expect(black.judge(try screen(statusBar: false)) == true)
    }

    @Test func aDarkListIsNotBlack() throws {
        let black = BlackPicture()
        // Thin grey letters on true black, three short lines on the whole screen.
        let list = try screen { context in
            context.setFillColor(CGColor(gray: 0.6, alpha: 1))
            for line in 0 ..< 3 { for letter in 0 ..< 18 { context.fill(CGRect(x: 80 + letter * 26, y: 1200 - line * 160, width: 6, height: 34)) } }
        }
        #expect(black.judge(list) == false)
        for color in [CGColor(gray: 0.12, alpha: 1), CGColor(red: 0, green: 0, blue: 0.4, alpha: 1)] {
            let plain = try screen { context in
                context.setFillColor(color)
                context.fill(CGRect(x: 0, y: 0, width: 1080, height: 2340))
            }
            #expect(black.judge(plain) == false)
        }
    }

    @Test func theLittleTheEncoderAddsToBlackDoesNotCount() {
        var luma = (0 ..< BlackPicture.width * BlackPicture.height).map { UInt8($0 % 7) }
        #expect(BlackPicture.isBlack(luma))
        for i in 0 ..< 40 { luma[BlackPicture.width * 40 + i] = 90 }
        #expect(!BlackPicture.isBlack(luma))
    }
}

/// The debug build's own arithmetic: two clocks that have nothing in common.
struct PaceMeterTests {
    @Test func latencyIsCountedFromThePhonesDrawingToTheRefreshHere() {
        var meter = PaceMeter()
        #expect(meter.latency(ahead: 0) == "LATENCY nothing")
        // The phone's clock reads 5000 when this Mac's reads 200. Every frame arrives after 20 ms and is shown after 50, one in ten after 90.
        for i in 0 ..< 100 {
            let drawn = 5000 + Double(i) / 60, here = drawn - 4800
            meter.note(arrived: here + 0.02, refresh: here + (i % 10 == 0 ? 0.09 : 0.05), drawn: drawn, .init(refresh: 0, interval: 1 / 60))
        }
        #expect(meter.latency(ahead: -4800) == "LATENCY frames=100 median=50 p95=90 min=50 max=90 arrived=20")
    }
}

struct CastGeometryTests {
    private let screen = CGRect(x: 0, y: 40, width: 1470, height: 890), upright = CGSize(width: 1080, height: 2340), flat = CGSize(width: 2340, height: 1080)

    @Test func theFirstWindowIsFourFifthsOfTheScreenAndInItsMiddle() {
        let frame = CastGeometry.frame(CastGeometry.first(visible: screen), picture: upright, visible: screen)
        #expect(frame.height == 712 && frame.width == 329)
        #expect(abs(frame.midX - screen.midX) <= 1 && abs(frame.midY - screen.midY) <= 1)
    }

    @Test func turningKeepsTheSizeAndTheMiddleAndBackIsTheSameWindow() {
        let first = CastGeometry.frame(CastGeometry.first(visible: screen), picture: upright, visible: screen)
        let turned = CastGeometry.frame(CastGeometry.place(of: first), picture: flat, visible: screen)
        #expect(turned.width == first.height && abs(turned.height - first.width) <= 1)
        #expect(abs(turned.midX - first.midX) <= 1 && abs(turned.midY - first.midY) <= 1)
        let back = CastGeometry.frame(CastGeometry.place(of: turned), picture: upright, visible: screen)
        #expect(abs(back.minX - first.minX) <= 2 && abs(back.width - first.width) <= 1 && back.height == first.height)
    }

    @Test(arguments: [2340.0, 2400, 1920, 2316]) func turningManyTimesDoesNotMoveIt(_ height: Double) {
        let pictures = [CGSize(width: height, height: 1080), CGSize(width: 1080, height: height)]
        let first = CastGeometry.frame(CastGeometry.first(visible: screen), picture: pictures[1], visible: screen)
        var frame = first
        for i in 0 ..< 100 { frame = CastGeometry.frame(CastGeometry.place(of: frame), picture: pictures[i % 2], visible: screen) }
        #expect(frame.size == first.size && abs(frame.minX - first.minX) <= 1 && abs(frame.minY - first.minY) <= 1, "\(first) -> \(frame)")
    }

    @Test func atTheEdgeTheTurnedWindowMovesIn() {
        let edge = CastGeometry.Place(longSide: 800, middle: CGPoint(x: 100, y: 500))
        let turned = CastGeometry.frame(edge, picture: flat, visible: screen)
        #expect(screen.contains(turned) && turned.minX == 0 && turned.width == 800)
    }

    @Test func aWindowLargerThanTheScreenShrinksInItsShapeAndATinyOneKeepsRoomForItsBar() {
        let huge = CastGeometry.frame(.init(longSide: 5000, middle: .zero), picture: flat, visible: screen)
        #expect(screen.contains(huge) && abs(huge.width / huge.height - 2340.0 / 1080) < 0.01)
        let tiny = CastGeometry.frame(.init(longSide: 50, middle: CGPoint(x: 700, y: 400)), picture: upright, visible: screen)
        #expect(tiny.width == 220 && abs(tiny.height / tiny.width - 2340.0 / 1080) < 0.01)
        #expect(CastGeometry.frame(.init(longSide: 800, middle: .zero), picture: .zero, visible: screen) == screen)
    }
}
