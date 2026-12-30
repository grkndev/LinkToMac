import Foundation

/// A file sent over QUIC, as one blocking call for `FileSender`'s queue (stage 2.5): make sure a session is open (asking the phone for one),
/// start the stream, wait for the phone's receipt while watching the cancel flag. Not main-actor: it blocks, so it must never run on main.
enum QuicFileRoute {
    /// A value handed from a callback to the waiting thread; the semaphore orders the write before the read.
    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    static let sessionWaitMs: Int64 = 10_000

    static func send(server: QuicServer, onLan: Bool, item: OutgoingItem, id: String, mime: String,
                     progress: @escaping @Sendable (Int64) -> Void, isCancelled: @escaping @Sendable () -> Bool) -> QuicRouteResult {
        if isCancelled() { return .cancelled }
        let opened = Box(false)
        let ready = DispatchSemaphore(value: 0)
        server.ensureSession(onLan: onLan, timeoutMs: sessionWaitMs) { ok in
            opened.value = ok
            ready.signal()
        }
        while ready.wait(timeout: .now() + 0.2) == .timedOut {
            if isCancelled() { return .cancelled }   // the wait itself ends by its own timeout; the session may still come up, which is harmless
        }
        guard opened.value else { return .unavailable }
        if isCancelled() { return .cancelled }
        guard let source = FileHandleSource(url: item.url) else { return .failed("Couldn't open \(item.name)", fatal: false) }
        defer { source.close() }
        let header = QuicFileStream.Header(dir: item.dir, id: id, mime: mime, mtime: Int64(item.mtime), name: item.name, size: Int64(item.size))
        let outcome = Box<QuicFileSender.Outcome?>(nil)
        let finished = DispatchSemaphore(value: 0)
        guard let sender = server.startFileSend(header: header, source: source, progress: progress, completion: { result in
            outcome.value = result
            finished.signal()
        }) else { return .unavailable }
        var cancelSent = false
        while finished.wait(timeout: .now() + 0.2) == .timedOut {
            if !cancelSent, isCancelled() {
                cancelSent = true
                sender.cancel()
            }
        }
        switch outcome.value {
        case .delivered: return .delivered
        case .cancelled: return .cancelled
        case .broke, nil: return .linkLost
        case .sourceChanged: return .failed("\(item.name) changed while sending", fatal: false)
        case let .refused(code):
            switch code {
            case .cancelled: return .cancelled   // on the phone, by the person holding it (stage 2.9)
            case .space: return .failed("\(item.name): your phone is out of space", fatal: false)
            case .busy, .tooMany: return .failed("\(item.name): your phone is busy receiving files", fatal: false)
            default: return .failed("\(item.name): your phone couldn't save it", fatal: false)
            }
        }
    }
}

