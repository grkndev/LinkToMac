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
    /// What is asked for. HEVC waits for stage 3.6, which measures how fast the Mac decodes it.
    var wish: VideoWish { testWish ?? settings.wish }

    @ObservationIgnored var onStart: (() -> Void)?
    @ObservationIgnored var onStop: (() -> Void)?
    @ObservationIgnored private var timer: Task<Void, Never>?

    /// How long to wait before saying what to do when no notification came, and how long an ending stays on the screen.
    private static let slowAfter = Duration.seconds(5), endingStays = Duration.seconds(12)

    func toggle() {
        if status.isRunning { onStop?() } else { onStart?() }
    }

    /// The request was not made.
    func notStarted(_ why: CastStatus) { status = why }

    func sessionChanged(_ state: QuicSession.State) { status = status.after(state) }

    private func statusChanged() {
        timer?.cancel()
        switch status {
        case .asking(slow: false): later(Self.slowAfter) { $0.status = .asking(slow: true) }
        case .ended: later(Self.endingStays) { $0.status = .idle }
        default: break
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
