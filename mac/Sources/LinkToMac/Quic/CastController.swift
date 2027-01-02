import Foundation
import Observation

/// The app's end of seeing the phone's screen: the Cast button's actions and what it says (QUIC plan, stage 3.2). `QuicService` makes it, feeds
/// it the session's states and carries its two actions out.
///
/// **Debug builds only until phase 3 is complete** (`isAvailable`): a release build keeps the "Soon" tile.
@MainActor
@Observable
final class CastController {
    #if DEBUG
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif

    private(set) var status: CastStatus = .idle {
        didSet { if status != oldValue { statusChanged() } }
    }

    /// What the user chose (Settings ▸ Screen, stage 3.5).
    let settings = CastSettings()
    /// Debug: asks for something else this once (`linktomac://cast?…`).
    @ObservationIgnored var testWish: VideoWish?
    /// What is asked for.
    var wish: VideoWish { testWish ?? settings.wish }

    /// Where the picture is seen (stage 3.6).
    @ObservationIgnored private(set) lazy var window = CastWindow(settings: settings)
    /// The phone's name, for the window.
    @ObservationIgnored var phoneName: () -> String? = { nil }

    @ObservationIgnored var onStart: (() -> Void)?
    @ObservationIgnored var onStop: (() -> Void)?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var because: CastState.End?

    /// How long to wait before saying what to do when no notification came, and how long an ending stays on the screen.
    private static let slowAfter = Duration.seconds(5), endingStays = Duration.seconds(12)

    func toggle() {
        if status.isRunning { onStop?() } else { onStart?() }
    }

    /// The request was not made.
    func notStarted(_ why: CastStatus) { status = why }

    func sessionChanged(_ state: QuicSession.State) {
        if state == .connected { because = nil }
        status = status.after(state, because: because)
    }

    /// The phone says something about its picture (stage 3.7).
    func phoneSaid(_ state: CastState) {
        if let end = state.end { because = end }
        if let visible = state.visible {
            window.appIsVisible(visible)
            #if DEBUG
            NSLog("[CastTest] APP %@", visible ? "on the screen" : "away")
            #endif
        }
    }

    private func statusChanged() {
        timer?.cancel()
        switch status {
        case .asking(slow: false): later(Self.slowAfter) { $0.status = .asking(slow: true) }
        case .ended: later(Self.endingStays) { $0.status = .idle }
        default: break
        }
        switch status {
        case .connecting: window.begin(phone: phoneName())   // before the first frame can come
        case .asking: window.close()   // one that still says how the last time ended
        case .live: break
        case let .ended(sentence): window.end(sentence)
        case .idle: window.close()
        }
        #if DEBUG
        NSLog("[CastTest] %@", status.line ?? "Idle")   // fixed sentences; `quic-device-test.sh cast` reads them
        #endif
    }

    private func later(_ delay: Duration, _ change: @escaping @MainActor (CastController) -> Void) {
        timer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            change(self)
        }
    }
}
