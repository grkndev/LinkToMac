import Foundation
import Testing

/// Settings ▸ Screen (QUIC plan, stage 3.5).
@MainActor
struct CastSettingsTests {
    private func fresh() -> (CastSettings, UserDefaults) {
        let defaults = UserDefaults(suiteName: "cast-settings-\(UUID().uuidString)")!
        return (CastSettings(defaults: defaults), defaults)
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
        #expect(CastSettings(defaults: defaults).wish == wish)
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
