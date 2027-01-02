import Foundation
import Testing

/// Settings ▸ Screen (QUIC plan, stage 3.5).
@MainActor
struct CastSettingsTests {
    private func fresh() -> (CastSettings, UserDefaults) {
        let defaults = UserDefaults(suiteName: "cast-settings-\(UUID().uuidString)")!
        return (CastSettings(defaults: defaults, hevc: false), defaults)
    }

    @Test func untouchedItAsksForTheBestAndAdapts() {
        #expect(fresh().0.wish == VideoWish())
    }

    @Test func everyChoiceReachesTheWishIsKeptAndIsToldOnce() {
        let (settings, defaults) = fresh()
        var told = 0
        settings.onChange = { told += 1 }
        settings.resolution = .p720
        settings.frameRate = .fps30
        settings.quality = .medium
        settings.adapt = false
        settings.adapt = false   // nothing new
        #expect(told == 4)
        var wish = VideoWish()
        (wish.maxRes, wish.fps, wish.maxKbps, wish.adapt) = (720, 30, 1600, false)
        #expect(settings.wish == wish)
        #expect(CastSettings(defaults: defaults, hevc: false).wish == wish)
    }

    @Test func aMacThatDecodesHEVCInHardwareAsksForItFirst() {
        let (_, defaults) = fresh()
        #expect(CastSettings(defaults: defaults, hevc: true).wish.codecs == [.hevc, .h264])
        #expect(CastSettings(defaults: defaults, hevc: false).wish.codecs == [.h264])
    }

    @Test func theWindowsPlaceIsKeptAndIsNoBusinessOfThePhone() {
        let (settings, defaults) = fresh()
        var told = 0
        settings.onChange = { told += 1 }
        #expect(settings.place == nil && !settings.onTop)
        settings.place = .init(longSide: 700, middle: CGPoint(x: -300.5, y: 420))
        settings.onTop = true
        let again = CastSettings(defaults: defaults)
        #expect(again.place == settings.place && again.onTop && told == 0)
        defaults.set([1.0], forKey: "castWindow")
        #expect(CastSettings(defaults: defaults).place == nil)
    }

    @Test func qualityIsAShareOfWhatSuchAPictureTakes() {
        let (settings, _) = fresh()
        settings.quality = .low
        #expect(settings.wish.maxKbps == 3960)
        settings.frameRate = .fps30
        #expect(settings.wish.maxKbps == 1980)
        settings.quality = .high
        #expect(settings.wish.maxKbps == nil)
    }
}
