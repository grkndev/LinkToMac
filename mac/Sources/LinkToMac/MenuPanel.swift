import SwiftUI
import AppKit

/// The menu-bar panel: the phone's status first, then what is in flight, what plays and the last copy, a primary
/// "Open Link to Mac" button, and — last, as in every Mac menu — Settings… and Quit. It is read-only status plus those actions; every setting lives in the
/// Settings window. Width is fixed at 340; the height follows the content.
struct MenuPanel: View {
    let client: RelayClient
    let proximity: ProximityMonitor
    let appearance: AppearanceStore
    let onOpenWindow: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    @State private var targeted = false

    var body: some View {
        Group {
            if targeted {
                // Dragging files over the panel: the panel becomes the drop target, until the drag leaves or drops.
                PanelDropContent(phoneName: client.phoneName ?? "your phone", outgoing: client.outgoingBatch)
                    .padding(14)
                    .frame(width: 340)
            } else {
                content
            }
        }
        .phoneFileDrop(client: client, isTargeted: $targeted)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            VStack(spacing: 8) {
                // A transfer is an extra section, never a replacement: it also shows while the link is away for a moment.
                transfers
                if client.isLinked {
                    if appearance.showMedia { MediaPanelRow(client: client) }
                    if let clip = client.lastClip, !clip.isEmpty { PanelCopyRow(text: Self.display(clip)) }
                } else {
                    waitingCard
                }
            }
            .padding(.top, hasCards ? 18 : 0)
            openButton.padding(.top, hasCards ? 16 : 18)
            if client.isLinked, !isTransferring { dropHint.padding(.top, 10) }
        }
        .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 14)
        .frame(width: 340, alignment: .leading)
        .safeAreaInset(edge: .bottom, spacing: 0) { menuItems }
    }

    private var isTransferring: Bool { client.outgoingBatch != nil || client.incomingFile != nil }

    /// Whether anything stands between the header and the button, which decides the spacing around it.
    private var hasCards: Bool {
        !client.isLinked || isTransferring || client.lastClip?.isEmpty == false || (appearance.showMedia && client.nowPlaying != nil)
    }

    // MARK: - Sections

    private var header: some View {
        PanelHeader(name: client.phoneName ?? "Android", connected: client.isLinked, status: statusLine, statusColor: status.color,
                    batteryLevel: client.isLinked ? client.phoneBatteryLevel : nil, charging: client.phoneCharging == true,
                    link: client.isLinked ? (client.lanPeerConnected ? "LAN" : "Relay") : nil)
    }

    /// "Connected · Nearby": the distance without its signal strength, which is for the Overview page.
    private var statusLine: String {
        guard client.isLinked, let distance = proximity.distanceText else { return status.text }
        return "\(status.text) · \(distance.prefix { $0 != " " })"
    }

    @ViewBuilder private var transfers: some View {
        if let batch = client.outgoingBatch { PanelTransferCard(batch: batch) { client.cancelOutgoing() } }
        if let file = client.incomingFile {
            PanelTransferCard(sending: false, name: file.name, detail: "\(file.percent)%", fraction: file.fraction,
                              onCancel: file.cancellable ? { client.cancelIncoming() } : nil)
        }
    }

    private var dropHint: some View {
        Text("Drop files on the menu icon to send").font(.system(size: 12)).foregroundStyle(M3.onSurfaceVariant)
            .frame(maxWidth: .infinity)
    }

    private var waitingCard: some View {
        Text("Open Link to Mac on your phone, or check that both are on the same Wi-Fi. The menu icon stays dimmed until it connects.")
            .font(.system(size: 12.5)).foregroundStyle(M3.onSurfaceVariant)
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(M3.surfaceContainer))
    }

    private var openButton: some View {
        Button(action: onOpenWindow) {
            HStack(spacing: 8) {
                Text("Open Link to Mac").font(.system(size: 13.5, weight: .semibold))
                Image(systemName: "arrow.up.forward.square").font(.system(size: 14))
            }
            .foregroundStyle(M3.onPrimary)
            .frame(maxWidth: .infinity).frame(height: 36)
            .background(Capsule().fill(M3.primary))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Menu items

    private var menuItems: some View {
        VStack(spacing: 0) {
            Rectangle().fill(M3.outlineVariant).frame(height: 1)
            VStack(spacing: 0) {
                MenuItem(title: "Settings…", shortcut: "⌘,", action: onOpenSettings)
                MenuItem(title: "Quit Link to Mac", shortcut: "⌘Q", action: onQuit)
            }
            .padding(.horizontal, 8).padding(.top, 7).padding(.bottom, 10)
        }
    }

    private struct MenuItem: View {
        let title: String
        let shortcut: String
        let action: () -> Void
        @State private var hovering = false
        var body: some View {
            Button(action: action) {
                HStack {
                    Text(title).font(.system(size: 13)).foregroundStyle(M3.onSurface)
                    Spacer(minLength: 0)
                    Text(shortcut).font(.system(size: 12.5)).foregroundStyle(M3.outline)
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? M3.surfaceContainerHigh : Color.clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        }
    }

    // MARK: - Derived

    /// A copied link reads better without its scheme ("github.com/…").
    private static func display(_ clip: String) -> String {
        let t = clip.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://"] where t.hasPrefix(prefix) { return String(t.dropFirst(prefix.count)) }
        return t
    }

    private struct StatusInfo { let text: String; let color: Color }

    private var status: StatusInfo {
        // A phone on either transport is a live link.
        if client.isLinked { return StatusInfo(text: "Connected", color: M3.success) }
        switch client.status {
        case .joined:
            return StatusInfo(text: "Waiting for phone", color: M3.warning)
        case .connecting, .connected:
            return StatusInfo(text: "Connecting…", color: M3.warning)
        case .disconnected:
            // No relay configured is the normal LAN-only setup, not an error.
            if !client.isRelayConfigured { return StatusInfo(text: "Waiting for phone", color: M3.warning) }
            return client.isActive
                ? StatusInfo(text: "Connecting…", color: M3.warning)
                : StatusInfo(text: "Disconnected", color: M3.onSurfaceVariant)
        case .error:
            if !client.isRelayConfigured { return StatusInfo(text: "Waiting for phone", color: M3.warning) }
            return StatusInfo(text: "Connection error", color: M3.error)
        }
    }
}
