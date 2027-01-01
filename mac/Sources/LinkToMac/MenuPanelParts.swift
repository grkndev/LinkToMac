import AppKit
import SwiftUI

// The pieces of the menu panel and of the menu-bar icon that only draw what they are given: no client, no
// store. `MenuPanel` and `StatusItemController` feed them, and they can be rendered on their own.

/// The panel's top row: the phone and its state on the left, its battery and the link on the right. Two lines
/// on each side with the same line heights, so they read as two rows; the right side takes only what it knows.
struct PanelHeader: View {
    let name: String
    let connected: Bool
    /// "Connected · Nearby", "Waiting for phone", …
    let status: String
    let statusColor: Color
    var batteryLevel: Int? = nil
    var charging = false
    /// "LAN" or "Relay"; nil while there is no link.
    var link: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(connected ? M3.primary : M3.surfaceContainerHigh)
                .frame(width: 46, height: 46)
                .overlay(Image(systemName: "iphone").font(.system(size: 21))
                    .foregroundStyle(connected ? M3.onPrimary : M3.onSurfaceVariant))
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 15, weight: .semibold)).foregroundStyle(M3.onSurface)
                    .lineLimit(1).frame(height: 20)
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(status).font(.system(size: 12)).foregroundStyle(M3.onSurfaceVariant).lineLimit(1)
                }
                .frame(height: 16)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                if let batteryLevel {
                    HStack(spacing: 5) {
                        Text("\(batteryLevel)%").font(.system(size: 13)).monospacedDigit()
                        Image(systemName: Self.batterySymbol(level: batteryLevel, charging: charging)).font(.system(size: 14))
                    }
                    .foregroundStyle(M3.onSurface).frame(height: 20)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Phone battery \(batteryLevel)%\(charging ? ", charging" : "")")
                }
                if let link {
                    Text(link).font(.system(size: 12)).foregroundStyle(M3.onSurfaceVariant).frame(height: 16)
                }
            }
            .fixedSize() // a long phone name gives way, never the numbers
        }
    }

    static func batterySymbol(level: Int, charging: Bool) -> String {
        if charging { return "battery.100.bolt" }
        switch level {
        case 88...: return "battery.100"
        case 63..<88: return "battery.75"
        case 38..<63: return "battery.50"
        case 13..<38: return "battery.25"
        default: return "battery.0"
        }
    }
}

/// One direction of a file transfer: which way, the file in flight, how far, and Cancel where it can be cancelled.
struct PanelTransferCard: View {
    let sending: Bool
    let name: String
    /// "42%" or "2 / 5 · 42%".
    let detail: String
    let fraction: Double
    /// A quiet second line ("1 waiting for Wi-Fi").
    var note: String? = nil
    var onCancel: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: sending ? "arrow.up" : "arrow.down").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(M3.primary).frame(width: 18)
                    .accessibilityLabel(sending ? "Sending" : "Receiving")
                Text(name).font(.system(size: 13)).foregroundStyle(M3.onSurface).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(detail).font(.system(size: 12)).foregroundStyle(M3.onSurfaceVariant).monospacedDigit().fixedSize()
                if let onCancel { PanelCancelButton(action: onCancel) }
            }
            .frame(height: 18)
            DSProgressBar(fraction: fraction, height: 4)
            if let note {
                Text(note).font(.system(size: 11.5)).foregroundStyle(M3.onSurfaceVariant)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(M3.surfaceContainer))
    }
}

extension PanelTransferCard {
    /// A batch to the phone: the file in flight, its place when there are several, and the whole batch's progress.
    init(batch: BatchProgress, onCancel: (() -> Void)? = nil) {
        let percent = "\(Int((batch.overallFraction * 100).rounded()))%"
        self.init(sending: true, name: batch.currentName, detail: batch.count > 1 ? "\(batch.index) / \(batch.count) · \(percent)" : percent,
                  fraction: batch.overallFraction, note: batch.waitingLabel, onCancel: onCancel)
    }
}

private struct PanelCancelButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovering ? M3.onSurface : M3.outline)
                .frame(width: 22, height: 22)
                .background(Circle().fill(hovering ? M3.surfaceContainerHigh : Color.clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Cancel")
        .accessibilityLabel("Cancel")
        .padding(.trailing, -5) // the glyph, not its hover circle, lines up with the bar below
    }
}

/// The last text that came from the phone, on one line.
struct PanelCopyRow: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard").font(.system(size: 13)).foregroundStyle(M3.primary).frame(width: 18)
            Text(text).font(.system(size: 13)).foregroundStyle(M3.onSurface).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "doc.on.doc").font(.system(size: 13)).foregroundStyle(M3.outline)
        }
        .padding(.horizontal, 14).frame(height: 42)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(M3.surfaceContainer))
        .help("Last copy")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last copy: \(text)")
    }
}

/// The menu-bar icon while files move: a ring that fills clockwise from the top around an arrow for the direction.
/// 18 pt like the normal icon, so nothing in the menu bar shifts, and a template image, so the system tints it.
enum TransferRingIcon {
    static func image(_ ring: TransferRing) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let center = NSPoint(x: 9, y: 9), radius: CGFloat = 7.5
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = 1.8
            NSColor.black.withAlphaComponent(0.28).setStroke()
            track.stroke()

            NSColor.black.setStroke()
            if ring.percent > 0 {
                let arc = NSBezierPath()
                if ring.percent >= 100 {
                    arc.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
                } else {
                    arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                                  endAngle: 90 - 3.6 * CGFloat(ring.percent), clockwise: true)
                }
                arc.lineWidth = 1.8
                arc.lineCapStyle = .round
                arc.stroke()
            }

            switch ring.direction {
            case .sending: arrow(x: 9, up: true, half: 3, head: 2.3, width: 1.5)
            case .receiving: arrow(x: 9, up: false, half: 3, head: 2.3, width: 1.5)
            case .both:
                arrow(x: 7.1, up: true, half: 2.6, head: 1.5, width: 1.2)
                arrow(x: 10.9, up: false, half: 2.6, head: 1.5, width: 1.2)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = ring.label
        return image
    }

    private static func arrow(x: CGFloat, up: Bool, half: CGFloat, head: CGFloat, width: CGFloat) {
        let tip: CGFloat = up ? 9 + half : 9 - half, tail: CGFloat = up ? 9 - half : 9 + half
        let back: CGFloat = up ? tip - head : tip + head
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: tail)); path.line(to: NSPoint(x: x, y: tip))
        path.move(to: NSPoint(x: x - head, y: back)); path.line(to: NSPoint(x: x, y: tip)); path.line(to: NSPoint(x: x + head, y: back))
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.stroke()
    }
}
