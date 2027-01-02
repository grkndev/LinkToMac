import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// What `CastPicture` needs of the thing that decodes and shows (a protocol so the rules can be tested without a screen).
protocol PictureRenderer: AnyObject {
    /// It cannot go on: nothing is shown any more until `reset`, and then only from a key frame on.
    var hasFailed: Bool { get }
    var isReady: Bool { get }
    func show(_ sample: CMSampleBuffer)
    func reset()
    /// What is on the screen right now, where macOS tells.
    func displayed() -> CVPixelBuffer?
}

/// The phone's frames on their way to the screen (QUIC plan, stage 3.6). Works on its own queue: a busy user interface never delays a frame.
///
/// A frame builds on the one before, so after anything that went wrong nothing can be shown but the next key frame. That one is asked for at once, and
/// again every `askAgain` until it is there.
final class CastPicture: @unchecked Sendable {
    /// Called on this object's queue.
    var onNeedsKey: (@Sendable () -> Void)?
    /// The picture has this size from now on.
    var onSize: (@Sendable (_ width: Int, _ height: Int) -> Void)?

    private let queue = DispatchQueue(label: "dev.grkn.LinkToMac.cast-picture", qos: .userInteractive)
    private let renderer: PictureRenderer
    private let now: @Sendable () -> Double
    private static let askAgain = 0.5

    private var parameterSets: [Data] = []
    private var format: CMVideoFormatDescription?
    private var codec = VideoCodec.h264
    private var size: (Int, Int)?
    private var waitsForKey = true
    private var askedAt: Double?
    private var stillWanted: (@Sendable (CGImage?) -> Void)?
    private var pacer = FramePacer()
    private var grid: FramePacer.Grid?
    private let black = BlackPicture()
    /// Where the layer does not say what it shows: what the last key frame was, and whether that still holds.
    private var layerTells = true, blackByKeyFrame: Bool?
    private var lastFrameAt = 0.0, askedAtRest = false
    /// A black picture makes small frames, even whole ones. Anything larger need not be decoded to know.
    private static let blackKeyFrame = 60_000, blackFrame = 8_000
    private(set) var shown = 0, failures = 0
    #if DEBUG
    /// Every sample that is shown, for the measurements.
    var onSample: (@Sendable (CMSampleBuffer, VideoCodec, _ isKey: Bool) -> Void)?
    /// The picture goes on after a failure, so many seconds later.
    var onBack: (@Sendable (Double) -> Void)?
    private var breaksNext = false, brokenAt: Double?
    private var paces = true, paceMeter = PaceMeter()
    #endif

    init(renderer: PictureRenderer, now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.renderer = renderer
        self.now = now
    }

    func show(_ frame: VideoFrame) {
        let arrived = now()
        queue.async { [self] in take(frame, arrived) }
    }

    /// When the Mac's screen refreshes. Until this is known every frame is shown as it comes.
    func refreshes(_ grid: FramePacer.Grid) { queue.async { [self] in self.grid = grid } }

    /// Another session begins, or this one is over.
    func restart() {
        queue.async { [self] in
            renderer.reset()
            (parameterSets, format, size, waitsForKey, askedAt) = ([], nil, nil, true, nil)
            pacer = FramePacer()
            (blackByKeyFrame, askedAtRest) = (nil, false)
            stillWanted?(nil)
            stillWanted = nil
        }
    }

    /// The phone's screen as it is now: the next key frame, which is asked for.
    func still(_ done: @escaping @Sendable (CGImage?) -> Void) {
        queue.async { [self] in
            stillWanted = done
            onNeedsKey?()
        }
    }

    /// Whether the picture is black all over (stage 3.7): an app that hides its screen looks like that. nil: nothing to look at.
    func isBlack(_ done: @escaping @Sendable (Bool?) -> Void) {
        queue.async { [self] in
            guard !waitsForKey else { return done(nil) }
            let shown = renderer.displayed()
            layerTells = shown != nil
            // A screen at rest sends nothing at all, so no key frame would ever come by itself. Once per picture is enough.
            if !layerTells, !askedAtRest, now() - lastFrameAt > 1 {
                askedAtRest = true
                onNeedsKey?()
            }
            done(shown.map(black.judge) ?? blackByKeyFrame)
        }
    }

    /// Waits until everything handed in before has been dealt with.
    func settle() { queue.sync {} }

    #if DEBUG
    /// Makes nonsense of the next frame, so the decoder fails. (Only emptying the layer would not do: for H.264 it goes on without a word.)
    func breakDecoder() { queue.async { [self] in breaksNext = true } }

    /// Shows every frame as it comes, to compare.
    func pace(_ wanted: Bool) { queue.async { [self] in (paces, paceMeter) = (wanted, PaceMeter()) } }
    func paceReport(_ done: @escaping @Sendable (String) -> Void) { queue.async { [self] in done(paceMeter.line(paced: paces, wait: pacer.wait)) } }

    func latency(ahead: Double, _ done: @escaping @Sendable (String) -> Void) { queue.async { [self] in done(paceMeter.latency(ahead: ahead)) } }

    func counts(_ done: @escaping @Sendable (_ shown: Int, _ failures: Int) -> Void) { queue.async { [self] in done(shown, failures) } }
    #endif

    private func take(_ frame: VideoFrame, _ arrived: Double) {
        if renderer.hasFailed {
            failures += 1
            renderer.reset()
            waitsForKey = true
            askedAt = nil
        }
        if let picture = frame.picture {
            begin(frame, picture)
        } else if !waitsForKey, !renderer.isReady {
            // It does not keep up. Leaving out one frame spoils all that follow, so better none until the next whole one.
            waitsForKey = true
        }
        var data = VideoUnits.parse(frame.data, codec: codec).picture
        #if DEBUG
        if breaksNext, !waitsForKey, !frame.isKey {
            (breaksNext, brokenAt) = (false, now())
            data = Data([0, 0, 0, 40]) + Data((0 ..< 40).map { UInt8($0 * 37 & 0xff) })
        }
        #endif
        guard !waitsForKey, let format, let sample = VideoUnits.sample(data, format, ptsUs: frame.ptsUs, at: time(frame, arrived)) else {
            if waitsForKey { ask() }
            return
        }
        renderer.show(sample)
        shown += 1
        lastFrameAt = now()
        if !layerTells { judge(frame) }
        #if DEBUG
        onSample?(sample, codec, frame.isKey)
        if let broken = brokenAt, frame.isKey {
            brokenAt = nil
            onBack?(now() - broken)
        }
        #endif
    }

    /// Half a refresh before the one it is meant for, so that no rounding anywhere makes it the one before or after.
    private func time(_ frame: VideoFrame, _ arrived: Double) -> Double? {
        guard let grid, let refresh = pacer.refresh(pts: Double(frame.ptsUs) / 1e6, arrived: arrived, grid: grid) else { return nil }
        #if DEBUG
        paceMeter.note(arrived: arrived, refresh: refresh, drawn: Double(frame.ptsUs) / 1e6, grid)
        if !paces { return nil }
        #endif
        return refresh - grid.interval / 2
    }

    private func begin(_ frame: VideoFrame, _ picture: VideoFrame.Picture) {
        let sets = VideoUnits.parse(frame.data, codec: picture.codec).parameterSets
        if sets != parameterSets || picture.codec != codec || format == nil {
            (parameterSets, codec, format) = (sets, picture.codec, VideoUnits.format(sets, codec: picture.codec))
        }
        guard format != nil else {
            waitsForKey = true
            return
        }
        waitsForKey = false
        askedAt = nil
        if size.map({ $0 != (picture.width, picture.height) }) ?? true {
            size = (picture.width, picture.height)
            onSize?(picture.width, picture.height)
        }
        if let done = stillWanted {
            stillWanted = nil
            done(VideoUnits.still(frame))
        }
    }

    /// The other way to know that the picture is black, when the layer does not tell: a key frame comes at least every ten seconds.
    private func judge(_ frame: VideoFrame) {
        if frame.isKey {
            blackByKeyFrame = frame.data.count <= Self.blackKeyFrame ? VideoUnits.decoded(frame).flatMap(black.judge) : false
        } else if frame.data.count > Self.blackFrame {
            (blackByKeyFrame, askedAtRest) = (false, false)   // another picture
        }
    }

    private func ask() {
        let time = now()
        guard askedAt.map({ time - $0 >= Self.askAgain }) ?? true else { return }
        askedAt = time
        onNeedsKey?()
    }
}

/// The real one: a layer that decodes in hardware and shows each frame as soon as it can.
final class LayerRenderer: PictureRenderer, @unchecked Sendable {
    let layer: AVSampleBufferDisplayLayer
    private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    private var decodeFailed = false
    private var observer: NSObjectProtocol?

    @MainActor init() {
        layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        renderer = layer.sampleBufferRenderer
        // The layer runs on the host clock, so a sample can name the refresh it is for.
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            layer.controlTimebase = timebase
        }
        observer = NotificationCenter.default.addObserver(forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer, queue: nil) { [weak self] _ in
            self?.note(true)
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func note(_ failed: Bool) { lock.withLock { decodeFailed = failed } }

    var hasFailed: Bool { lock.withLock { decodeFailed } || renderer.status == .failed || renderer.requiresFlushToResumeDecoding }
    var isReady: Bool { renderer.isReadyForMoreMediaData }
    func show(_ sample: CMSampleBuffer) { renderer.enqueue(sample) }

    /// Apple promises this only for a layer that stands still. macOS 27 answers while it runs as well, up to a second late; where it does not, and before
    /// macOS 14.4, `CastPicture` looks at the key frames instead.
    func displayed() -> CVPixelBuffer? {
        guard #available(macOS 14.4, *) else { return nil }
        return renderer.displayedPixelBuffer()
    }

    func reset() {
        renderer.flush()
        note(false)
    }
}
