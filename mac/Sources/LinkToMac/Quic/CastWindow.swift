import AppKit
import AVFoundation
import SwiftUI

/// What the window says besides the picture.
@MainActor
@Observable
final class CastWindowModel {
    var phone = "Your phone"
    var onTop = false
    /// Why the picture is over; the last one stays behind it, darkened.
    var ended: String?
    /// The one app that is shared is not on the phone's screen; the last picture stays behind the words until it is back (stage 3.7).
    var away = false
    /// The picture has been black for a while.
    var hint = false
    var note: String?

    var covered: Bool { ended != nil || away }
    static let awaySentence = "The app you share is not on your phone's screen."
}

/// The window with the phone's screen (QUIC plan, stage 3.6): nothing but the picture, with round corners. A bar lies over its top while the mouse is
/// over it: close, minimise, full screen, the phone's name, keep on top, copy the screen. Moved by dragging the picture anywhere. Closing it stops the
/// sharing: a screen that is shared and not seen would be wrong.
@MainActor
final class CastWindow: NSObject, NSWindowDelegate {
    let picture: CastPicture
    let model = CastWindowModel()
    /// The user closed it while the picture was running.
    var onClose: (() -> Void)?
    /// The phone's screen as PNG, for the clipboard.
    var onCopy: ((Data) -> Void)?

    private let settings: CastSettings
    private let renderer = LayerRenderer()
    private var window: CastNSWindow?
    private var content: CastContentView?
    private var size = CGSize.zero
    /// Where the user left it. Not read back from the window: a picture that had to move in from the edge of the screen goes back when the phone is turned back.
    private var place = CastGeometry.Place(longSide: 0, middle: .zero)
    private var movesItself = false
    private var refreshes: CADisplayLink?
    /// Frames may open the window. Not any more once it was closed, until the next session.
    private var mayOpen = false
    private var noteTimer: Task<Void, Never>?
    private var looking: Task<Void, Never>?
    private var blackLooks = 0

    init(settings: CastSettings) {
        self.settings = settings
        picture = CastPicture(renderer: renderer)
        super.init()
        picture.onSize = { [weak self] width, height in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.sized(CGSize(width: width, height: height)) } }
        }
    }

    // MARK: from the session

    func begin(phone: String?) {
        mayOpen = true
        model.phone = phone ?? "Your phone"
        (model.ended, model.away) = (nil, false)
        looked(black: nil)
        content?.update()
        picture.restart()
    }

    /// Over, and the user should read why. A window that never opened has nothing to say here (the Overview does).
    func end(_ sentence: String) {
        mayOpen = false
        guard window != nil else { return }
        if window?.styleMask.contains(.fullScreen) == true { window?.toggleFullScreen(nil) }
        (model.ended, model.away) = (sentence, false)
        looked(black: nil)
        content?.update()
    }

    /// One app is shared, and it left the phone's screen or came back. The sharing goes on.
    func appIsVisible(_ visible: Bool) {
        model.away = !visible && model.ended == nil
        if model.away { looked(black: nil) }
        content?.update()
    }

    // MARK: a black picture

    private static let lookEvery = Duration.milliseconds(500), blackAfter = 4

    private func look() {
        looking?.cancel()
        looking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.lookEvery)
                guard let self, !Task.isCancelled else { return }
                guard !self.model.covered else { continue }
                self.picture.isBlack { [weak self] black in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.looked(black: black) } }
                }
            }
        }
    }

    /// Two seconds of black bring the hint; anything else takes it away at once.
    private func looked(black: Bool?) {
        blackLooks = black == true && !model.covered ? blackLooks + 1 : 0
        let hint = blackLooks > Self.blackAfter
        guard hint != model.hint else { return }
        model.hint = hint
        content?.update()
        #if DEBUG
        NSLog("[CastTest] HINT %@", hint ? "on" : "off")
        #endif
    }

    func close() {
        mayOpen = false
        window?.delegate = nil
        window?.close()
        stopWatching()
        window = nil
        content = nil
        size = .zero
        picture.restart()
    }

    // MARK: the window

    private func sized(_ new: CGSize) {
        guard mayOpen else { return }
        size = new
        if let window { turn(window) } else { open() }
    }

    private static func visible(_ screen: NSScreen?) -> CGRect {
        (screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    }

    private func open() {
        let screen = settings.place.flatMap { place in NSScreen.screens.first { $0.visibleFrame.contains(place.middle) } } ?? NSScreen.main
        let visible = Self.visible(screen)
        place = settings.place ?? CastGeometry.first(visible: visible)
        let window = CastNSWindow(contentRect: CastGeometry.frame(place, picture: size, visible: visible),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = model.phone
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.appearance = NSAppearance(named: .darkAqua)   // the bar lies on a picture, not on a page
        window.delegate = self
        let content = CastContentView(picture: renderer.layer, model: model)
        content.onPin = { [weak self] in self?.pin() }
        content.onCopy = { [weak self] in self?.copyScreen() }
        content.onDismiss = { [weak self] in self?.close() }
        window.contentView = content
        window.makeFirstResponder(content)
        self.window = window
        self.content = content
        model.onTop = settings.onTop
        window.level = settings.onTop ? .floating : .normal
        shape(window)
        put(window, animate: false)
        WindowChrome.keepTrafficLights(in: window, left: 12, top: 12)
        content.update()
        // In front, but without taking the keyboard from whatever the user does meanwhile: the yes was given on the phone.
        window.orderFrontRegardless()
        refreshes = content.displayLink(target: self, selector: #selector(refreshed))
        refreshes?.add(to: .main, forMode: .common)
        look()
        say(window)
    }

    private func stopWatching() {
        refreshes?.invalidate()
        looking?.cancel()
        (blackLooks, model.hint, model.away) = (0, false, false)
    }

    /// Only says when the screen refreshes, which `CastPicture` counts on from: nothing waits for the main thread here.
    @objc private func refreshed(_ link: CADisplayLink) {
        picture.refreshes(.init(refresh: link.targetTimestamp, interval: link.targetTimestamp - link.timestamp))
    }

    /// The phone was turned, or the picture got another shape.
    private func turn(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        shape(window)
        put(window, animate: window.isVisible)
        say(window)
    }

    private func put(_ window: NSWindow, animate: Bool) {
        movesItself = true
        window.setFrame(CastGeometry.frame(place, picture: size, visible: Self.visible(window.screen)), display: true, animate: animate)
        movesItself = false
    }

    private func shape(_ window: NSWindow) {
        window.contentAspectRatio = size
        window.contentMinSize = CastGeometry.minimum(picture: size)
    }

    #if DEBUG
    /// For the device script: the size the window has now.
    private func say(_ window: NSWindow) { NSLog("[CastTest] WINDOW %dx%d", Int(window.frame.width), Int(window.frame.height)) }
    #else
    private func say(_ window: NSWindow) {}
    #endif

    /// The user moved or resized it.
    private func remember() {
        guard let window, window.isVisible, !movesItself, content?.fillsScreen == false, !window.styleMask.contains(.fullScreen) else { return }
        place = CastGeometry.place(of: window.frame)
        settings.place = place
    }

    private func pin() {
        settings.onTop.toggle()
        model.onTop = settings.onTop
        window?.level = settings.onTop ? .floating : .normal
    }

    private func copyScreen() {
        guard !model.covered else { return }
        picture.still { image in
            let png = image.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.copied(png) } }
        }
    }

    private func copied(_ png: Data?) {
        if let png { onCopy?(png) }
        model.note = png == nil ? "Could not copy the screen" : "Copied"
        content?.update()
        noteTimer?.cancel()
        noteTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            self?.model.note = nil
            self?.content?.update()
        }
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        let running = model.ended == nil
        mayOpen = false
        stopWatching()
        window = nil
        content = nil
        size = .zero
        picture.restart()
        if running { onClose?() }
    }

    func windowDidMove(_ notification: Notification) { remember() }
    func windowDidEndLiveResize(_ notification: Notification) { remember() }

    func windowWillEnterFullScreen(_ notification: Notification) {
        window?.contentResizeIncrements = NSSize(width: 1, height: 1)   // takes the fixed shape away, or the full screen would keep it
        content?.fillsScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        content?.fillsScreen = false
        guard let window else { return }
        turn(window)   // the phone may have been turned meanwhile
        window.level = settings.onTop ? .floating : .normal
    }
}

/// Esc leaves the full screen (a window without a cancel button ignores it otherwise).
final class CastNSWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        if styleMask.contains(.fullScreen) { toggleFullScreen(nil) }
    }
}

/// The picture, and above it the parts that come and go.
final class CastContentView: NSView {
    var onPin: (() -> Void)?
    var onCopy: (() -> Void)?
    var onDismiss: (() -> Void)?
    var fillsScreen = false { didSet { update() } }

    static let barHeight: CGFloat = 36
    private static let hintHeight: CGFloat = 84
    private static let corner: CGFloat = 20

    private let picture: CALayer
    private let model: CastWindowModel
    private var bar: NSView!
    private var ending: NSView!
    private var note: NSView!
    private var hint: NSView!
    private var hovering = false

    init(picture: CALayer, model: CastWindowModel) {
        self.picture = picture
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.addSublayer(picture)
        bar = Self.part(CastBar(model: model, onPin: { [weak self] in self?.onPin?() }, onCopy: { [weak self] in self?.onCopy?() }))
        ending = Self.part(CastEnding(model: model, onDismiss: { [weak self] in self?.onDismiss?() }))
        note = Self.part(CastNote(model: model))
        hint = Self.part(CastHint())
        for view in [hint, ending, bar, note] as [NSView] { addSubview(view) }
        bar.alphaValue = 0
        update()
    }

    /// Without the safe area: it would keep everything below a title bar that is not there.
    private static func part(_ view: some View) -> NSView {
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        return host
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not from a nib") }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    /// ⌘C, through the Edit menu.
    @objc func copy(_ sender: Any?) { onCopy?() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // the picture follows the edge of the window, it does not glide after it
        picture.frame = bounds
        CATransaction.commit()
        bar.frame = NSRect(x: 0, y: bounds.height - Self.barHeight, width: bounds.width, height: Self.barHeight)
        ending.frame = bounds
        hint.frame = NSRect(x: 0, y: 16, width: bounds.width, height: Self.hintHeight)
        note.frame = NSRect(x: 0, y: model.hint ? 16 + Self.hintHeight : 16, width: bounds.width, height: 34)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; update() }
    override func mouseExited(with event: NSEvent) { hovering = false; update() }

    func update() {
        layer?.cornerRadius = fillsScreen ? 0 : Self.corner
        ending.isHidden = !model.covered
        hint.isHidden = !model.hint
        note.isHidden = model.note == nil
        needsLayout = true
        let showsBar = (hovering || model.covered) && !fillsScreen
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            bar.animator().alphaValue = showsBar ? 1 : 0
            // In the full screen macOS brings its own bar down with these buttons.
            for type in [.closeButton, .miniaturizeButton, .zoomButton] as [NSWindow.ButtonType] {
                window?.standardWindowButton(type)?.animator().alphaValue = showsBar || fillsScreen ? 1 : 0
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        update()
    }
}

// MARK: - The parts above the picture

struct CastBar: View {
    let model: CastWindowModel
    let onPin: () -> Void
    let onCopy: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            // As much room on the left as the traffic lights take and on the right as the buttons do, so the name stands in the middle.
            Color.clear.frame(width: 68, height: 1)
            Text(model.phone).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                .frame(maxWidth: .infinity)
            Group {
                button(model.onTop ? "pin.fill" : "pin", model.onTop ? "Do not keep on top" : "Keep on top", onPin)
                button("camera", "Copy the screen (⌘C)", onCopy)
            }
            .opacity(model.covered ? 0 : 1).allowsHitTesting(!model.covered)
        }
        .padding(.horizontal, 8)
        .frame(height: CastContentView.barHeight)
        .background(.ultraThinMaterial)
        .environment(\.colorScheme, .dark)
    }

    private func button(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white)
                .frame(width: 28, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
}

/// The last picture, darkened, and why there is no newer one: it is over, or the shared app is not on the phone's screen.
struct CastEnding: View {
    let model: CastWindowModel
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)   // blurred as well as darkened, or the sentence is lost in the text below it
            Color.black.opacity(0.5)
            VStack(spacing: 14) {
                Image(systemName: model.ended == nil ? "app.dashed" : "iphone.slash").font(.system(size: 30, weight: .light)).foregroundStyle(.white.opacity(0.9))
                Text(model.ended ?? CastWindowModel.awaySentence).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text(model.ended == nil ? "It goes on when you open the app again." : "Click to close").font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.65))
            }
            .padding(.horizontal, 24)
        }
        .environment(\.colorScheme, .dark)
        .contentShape(Rectangle())
        .onTapGesture { if model.ended != nil { onDismiss() } }
    }
}

/// Below a picture that has been black for a while. It only asks: the screen may really be black.
struct CastHint: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "eye.slash").font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.85))
            Text("Nothing to see? Some apps, such as banking apps, hide their screen.").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(white: 0.17)))
        .frame(maxWidth: 330).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
    }
}

struct CastNote: View {
    let model: CastWindowModel

    var body: some View {
        Text(model.note ?? "").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 30)
            .background(Capsule().fill(.black.opacity(0.7)))
            .frame(maxWidth: .infinity)
            .allowsHitTesting(false)
    }
}
