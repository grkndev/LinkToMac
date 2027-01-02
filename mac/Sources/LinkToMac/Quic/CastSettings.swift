import CoreGraphics
import Foundation
import Observation
import VideoToolbox

/// How the phone's screen should look (Settings ▸ Screen; QUIC plan, stage 3.5), kept in UserDefaults. With `adapt` the other three are the most, and the
/// phone goes below them while the link is slow; without it they are what is used.
@MainActor
@Observable
final class CastSettings {
    enum Resolution: Int, CaseIterable, Sendable {
        case p1080 = 1080, p720 = 720
        var label: String { "\(rawValue)p" }
    }

    enum FrameRate: Int, CaseIterable, Sendable {
        case fps60 = 60, fps30 = 30
        var label: String { "\(rawValue) fps" }
    }

    /// How much of the bitrate such a picture typically takes.
    enum Quality: String, CaseIterable, Sendable {
        case high, medium, low
        var label: String { rawValue.capitalized }
        var percent: Int { switch self { case .high: 100; case .medium: 60; case .low: 33 } }
    }

    var adapt: Bool { didSet { save(adapt, "castAdapt", oldValue != adapt) } }
    var resolution: Resolution { didSet { save(resolution.rawValue, "castResolution", oldValue != resolution) } }
    var frameRate: FrameRate { didSet { save(frameRate.rawValue, "castFrameRate", oldValue != frameRate) } }
    var quality: Quality { didSet { save(quality.rawValue, "castQuality", oldValue != quality) } }

    /// The window with the picture (stage 3.6): in front of other apps, and where it was last. Nothing the phone has to know.
    var onTop: Bool { didSet { defaults.set(onTop, forKey: "castOnTop") } }
    @ObservationIgnored var place: CastGeometry.Place? {
        didSet { defaults.set(place.map { [Double($0.longSide), Double($0.middle.x), Double($0.middle.y)] }, forKey: "castWindow") }
    }

    /// A setting changed: a picture that is being shown follows at once.
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    private let hevc: Bool

    /// HEVC looks better at the same bitrate, and a Mac that decodes it in hardware is no slower with it (measured in stage 3.6: 1.9 ms a frame, H.264 2.4).
    init(defaults: UserDefaults = .standard, hevc: Bool = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
        self.defaults = defaults
        self.hevc = hevc
        adapt = defaults.object(forKey: "castAdapt") as? Bool ?? true
        resolution = Resolution(rawValue: defaults.integer(forKey: "castResolution")) ?? .p1080
        frameRate = FrameRate(rawValue: defaults.integer(forKey: "castFrameRate")) ?? .fps60
        quality = defaults.string(forKey: "castQuality").flatMap(Quality.init) ?? .high
        onTop = defaults.bool(forKey: "castOnTop")
        if let p = defaults.array(forKey: "castWindow") as? [Double], p.count == 3, p[0] > 0 {
            place = .init(longSide: p[0], middle: CGPoint(x: p[1], y: p[2]))
        }
    }

    /// What the phone is asked for.
    var wish: VideoWish {
        var wish = VideoWish()
        if hevc { wish.codecs = [.hevc, .h264] }   // best first; a phone without an HEVC encoder takes the other
        wish.maxRes = resolution.rawValue
        wish.fps = frameRate.rawValue
        wish.adapt = adapt
        if quality != .high { wish.maxKbps = VideoWish.typicalKbps(maxRes: wish.maxRes, fps: wish.fps) * quality.percent / 100 }
        return wish
    }

    private func save(_ value: Any, _ key: String, _ changed: Bool) {
        guard changed else { return }
        defaults.set(value, forKey: key)
        onChange?()
    }
}
