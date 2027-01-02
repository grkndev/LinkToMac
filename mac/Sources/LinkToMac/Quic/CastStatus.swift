import Foundation

/// What the user is told about "show me my phone's screen" (QUIC plan, stage 3.2), worked out from the session's state. Pure, so every ending
/// has a tested sentence; `CastController` keeps the current one.
enum CastStatus: Equatable, Sendable {
    case idle
    /// The phone's user is being asked. `slow`: long enough without an answer to say what to do when no notification came.
    case asking(slow: Bool)
    case connecting
    case live
    /// It is over, with a sentence when the user has to know why.
    case ended(String)

    var isRunning: Bool {
        switch self {
        case .asking, .connecting, .live: return true
        case .idle, .ended: return false
        }
    }

    /// The line under the Cast button, nil when there is nothing to say.
    var line: String? {
        switch self {
        case .idle: return nil
        case .asking(slow: false): return "Tap the notification on your phone to share its screen."
        case .asking(slow: true): return "Tap the notification on your phone. No notification? Open Link to Mac on your phone."
        case .connecting: return "Connecting…"
        case .live: return "Connected. Your phone is sharing its screen."
        case let .ended(sentence): return sentence
        }
    }

    static let occupied = CastStatus.ended("A file is being transferred. Try again when it is done.")
    static let notReachable = CastStatus.ended("Needs your phone on the same Wi-Fi.")
    static let tooOld = CastStatus.ended("Update Link to Mac on your phone to see its screen here.")

    /// A request that was not made, or that the phone turned down.
    static func refused(_ reason: QuicRejectReason) -> CastStatus {
        switch reason {
        case .denied: return .ended("Declined on your phone.")
        case .timeout: return .ended("Nobody answered on your phone.")
        case .relay: return notReachable
        case .unsupported: return tooOld
        case .busy: return .ended("Your phone is busy with a transfer. Try again in a moment.")
        }
    }

    /// The session changed while this was `self`. `because`: what the phone said about the end, if anything.
    func after(_ state: QuicSession.State, because: CastState.End? = nil) -> CastStatus {
        switch state {
        case .idle: return .idle
        case .requested: return .asking(slow: false)
        case .accepted, .offered: return .connecting
        case .connected: return .live
        case let .ended(end):
            switch end {
            case .localEnded: return .idle
            case let .peerRejected(reason): return .refused(reason)
            case .acceptTimeout: return .refused(.timeout)
            case .peerEnded:
                guard self == .live else { return .ended("Your phone could not start sharing its screen.") }
                switch because {
                case nil: return .ended("Stopped on your phone.")
                case .screenOff: return .ended("Your phone's screen went off.")
                case .failed: return .ended("Your phone could not go on sharing its screen.")
                }
            case .offerTimeout, .listenerFailed: return .ended("Could not connect to your phone.")
            case .connectionLost, .linkLost, .idleTimeout: return .ended("The connection to your phone was lost.")
            }
        }
    }
}
