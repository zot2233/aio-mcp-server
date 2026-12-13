import SwiftUI
import AppKit
import ServiceManagement

enum MainWindowVisibility {
    static let dragWidth: CGFloat = 220
    static let dragHeight: CGFloat = 28

    static func adjustedFrame(_ frame: CGRect, visibleFrames: [CGRect]) -> CGRect {
        let screens = visibleFrames.filter { $0.width > 0 && $0.height > 0 }
        guard !screens.isEmpty else { return frame }
        if screens.contains(where: { hasUsableDragRegion(frame, in: $0) }) {
            return frame
        }
        let screen = preferredScreen(for: frame, in: screens)
        var result = frame
        if !hasUsableLeadingEdge(frame, in: screen) {
            let requiredWidth = min(dragWidth, frame.width, screen.width)
            if frame.width <= screen.width {
                result.origin.x = clamp(frame.minX, screen.minX, screen.maxX - frame.width)
            } else {
                result.origin.x = clamp(frame.minX, screen.minX,
                                        screen.maxX - requiredWidth)
            }
        }
        if !hasUsableTopEdge(frame, in: screen) {
            if frame.height <= screen.height {
                result.origin.y = clamp(frame.minY, screen.minY, screen.maxY - frame.height)
            } else {
                result.origin.y = screen.maxY - frame.height
            }
        }
        return result
    }

    private static func hasUsableDragRegion(_ frame: CGRect, in screen: CGRect) -> Bool {
        hasUsableLeadingEdge(frame, in: screen) && hasUsableTopEdge(frame, in: screen)
    }

    private static func hasUsableLeadingEdge(_ frame: CGRect, in screen: CGRect) -> Bool {
        let requiredWidth = min(dragWidth, frame.width, screen.width)
        guard requiredWidth > 0 else { return false }
        let leading = CGRect(x: frame.minX, y: screen.minY,
                             width: min(dragWidth, frame.width), height: screen.height)
        let visibleWidth = leading.intersection(screen).width
        return !leading.intersection(screen).isNull
            && visibleWidth + 0.5 >= requiredWidth
    }

    private static func hasUsableTopEdge(_ frame: CGRect, in screen: CGRect) -> Bool {
        let requiredHeight = min(dragHeight, frame.height, screen.height)
        guard requiredHeight > 0 else { return false }
        let top = CGRect(x: screen.minX, y: frame.maxY - min(dragHeight, frame.height),
                         width: screen.width, height: min(dragHeight, frame.height))
        let intersection = top.intersection(screen)
        return !intersection.isNull
            && intersection.height + 0.5 >= requiredHeight
    }

    private static func preferredScreen(for frame: CGRect, in screens: [CGRect]) -> CGRect {
        screens.max { lhs, rhs in
            let lhsArea = overlapArea(frame, lhs)
            let rhsArea = overlapArea(frame, rhs)
            if lhsArea != rhsArea { return lhsArea < rhsArea }
            return distance(from: frame, to: lhs) > distance(from: frame, to: rhs)
        } ?? screens[0]
    }

    private static func overlapArea(_ frame: CGRect, _ screen: CGRect) -> CGFloat {
        let intersection = frame.intersection(screen)
        guard !intersection.isNull else { return 0 }
        return max(0, intersection.width) * max(0, intersection.height)
    }

    private static func distance(from frame: CGRect, to screen: CGRect) -> CGFloat {
        let dx = max(screen.minX - frame.maxX, frame.minX - screen.maxX, 0)
        let dy = max(screen.minY - frame.maxY, frame.minY - screen.maxY, 0)
        return hypot(dx, dy)
    }

    private static func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
        min(max(value, lower), max(lower, upper))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    lazy var menuBarIcon: NSImage = {
        let renderer = ImageRenderer(content: AIOMMark(size: 18, monochrome: true))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        return image
    }()

    static let mainWindowIdentifier = "aio.main-window"

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var mainWindow: NSWindow?
    private weak var originalMainWindowDelegate: NSWindowDelegate?
    var makeMainContent: () -> AnyView = { AnyView(ContentView()) }
    var windowCandidates: (() -> [NSWindow])?
    var visibleFrames: (() -> [CGRect])?

    @discardableResult
    private func claimMainWindow(_ w: NSWindow) -> NSWindow {
        if w.delegate !== self {
            originalMainWindowDelegate = w.delegate
            w.delegate = self
        }
        mainWindow = w
        w.identifier = NSUserInterfaceItemIdentifier(Self.mainWindowIdentifier)
        return w
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        if NSStringFromSelector(aSelector).hasPrefix("window"),
           let original = originalMainWindowDelegate {
            return original.responds(to: aSelector)
        }
        return false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if NSStringFromSelector(aSelector).hasPrefix("window"),
           let original = originalMainWindowDelegate,
           original.responds(to: aSelector) {
            return original
        }
        return super.forwardingTarget(for: aSelector)
    }

    private func existingMainWindow() -> NSWindow? {
        if let mainWindow { return mainWindow }
        let candidates = windowCandidates?() ?? NSApp.windows
        if let identified = candidates.first(where: {
            $0.identifier?.rawValue == Self.mainWindowIdentifier
        }) {
            return claimMainWindow(identified)
        }
        if let window = candidates.first(where: {
            $0.canBecomeMain || ($0.title == appDisplayName && $0.contentView != nil)
        }) {
            return claimMainWindow(window)
        }
        return nil
    }

    func resolveMainWindow() -> NSWindow {
        if let existing = existingMainWindow() { return existing }
        return createFallbackWindow()
    }

    private func configureWindow(_ w: NSWindow) {
        if w.title.isEmpty { w.title = appDisplayName }
        // 2026-12-13 审查 C13：按屏幕可用区域计算内容尺寸。原实现只在
        // 2026-12-13 复审 R7：与最小约束共用 WindowLayout.windowSizing 同一口径。
        let visible = (w.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let chrome = CGSize(width: max(0, w.frame.width - w.contentLayoutRect.width),
                            height: max(0, w.frame.height - w.contentLayoutRect.height))
        let target = WindowLayout.windowSizing(visibleFrame: visible, chrome: chrome).target
        if abs(w.contentLayoutRect.width - target.width) > 1
            || abs(w.contentLayoutRect.height - target.height) > 1 {
            w.setContentSize(NSSize(width: target.width, height: target.height))
            w.center()
        }
        w.isOpaque = false
        w.backgroundColor = .clear
        w.titlebarAppearsTransparent = true
        w.styleMask.insert(.fullSizeContentView)
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        w.hasShadow = true
        w.styleMask.remove(.resizable)
        w.collectionBehavior.remove(.fullScreenPrimary)
        w.collectionBehavior.insert(.fullScreenNone)
        w.standardWindowButton(.zoomButton)?.isHidden = false
        w.toolbar?.isVisible = false
    }

    private func removeSidebarToggle(retries: Int = 8) {
        for w in NSApp.windows {
            guard let toolbar = w.toolbar else { continue }
            for item in toolbar.items.reversed()
            where item.itemIdentifier.rawValue.lowercased().contains("togglesidebar") {
                if let idx = toolbar.items.firstIndex(of: item) {
                    toolbar.removeItem(at: idx)
                }
            }
            if toolbar.isVisible { toolbar.isVisible = false }
        }
        guard retries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.removeSidebarToggle(retries: retries - 1)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let appearance = ProcessInfo.processInfo.environment["AIO_APPEARANCE"]?.lowercased() {
            switch appearance {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            default: break
            }
        }
        NSApp.setActivationPolicy(.accessory)
        installMenuBarIcon()
        removeSidebarToggle()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification,
                     NSWindow.didEndLiveResizeNotification,
                     NSWindow.didExitFullScreenNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.removeSidebarToggle(retries: 2)
            }
        }
        registerLoginItem()
        if ProcessInfo.processInfo.environment["AIO_OPEN_WINDOW"] == "1" {
            DispatchQueue.main.async { [weak self] in self?.openMainWindow() }
        }
    }

    private func registerLoginItem() {
        let service = SMAppService.mainApp
        let statusText: String
        switch service.status {
        case .enabled: statusText = "enabled"
        case .requiresApproval: statusText = "requiresApproval"
        case .notRegistered: statusText = "notRegistered"
        case .notFound: statusText = "notFound"
        @unknown default: statusText = "unknown(\(service.status.rawValue))"
        }
        guard service.status != .enabled else {
            probe("autostart already enabled")
            return
        }
        do {
            try service.register()
            probe("autostart register ok, status=\(statusText)->\(service.status == .enabled ? "enabled" : statusText)")
        } catch {
            probe("autostart register failed: \(error.localizedDescription)")
        }
    }

    private func probe(_ line: String) {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AIOMCPManager.log")
        let stamped = "\(Date().description(with: .current)) [autostart] \(line)\n"
        if let fh = FileHandle(forWritingAtPath: path.path) {
            defer { try? fh.close() }
            fh.seekToEndOfFile()
            if let data = stamped.data(using: .utf8) { fh.write(data) }
        } else {
            try? stamped.write(to: path, atomically: true, encoding: .utf8)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func installMenuBarIcon() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let height = NSStatusBar.system.thickness
        let view = StatusMarkView(image: menuBarIcon,
                                  frame: NSRect(x: 0, y: 0, width: 30, height: height))
        view.onClick = { [weak self] in self?.openMainWindow() }
        view.onRightClick = { [weak self] in self?.showStatusMenu() }
        item.view = view
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: T("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        statusMenu = menu
        statusItem = item
    }

    private func showStatusMenu() {
        guard let menu = statusMenu, let view = statusItem?.view else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    private func presentMainWindow(_ w: NSWindow) {
        claimMainWindow(w)
        configureWindow(w)
        removeSidebarToggle(retries: 0)
        if !w.styleMask.contains(.fullScreen) {
            let screens = visibleFrames?() ?? NSScreen.screens.map(\.visibleFrame)
            let safeFrame = MainWindowVisibility.adjustedFrame(w.frame,
                                                               visibleFrames: screens)
            if safeFrame != w.frame { w.setFrame(safeFrame, display: true) }
        }
        if w.isMiniaturized { w.deminiaturize(nil) }
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func openMainWindow() {
        NSApp.setActivationPolicy(.accessory)
        let window = resolveMainWindow()
        presentMainWindow(window)
        removeSidebarToggle(retries: 10)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return false
    }

    private func createFallbackWindow() -> NSWindow {
        if let existing = existingMainWindow() { return existing }
        // 2026-12-13 审查 C13：同样按屏幕可用区域取尺寸，小屏不出屏。
        // 2026-12-13 复审 R7：新窗口尚无真实 chrome，按标题栏 28pt 估，走同一纯函数。
        let visible = NSScreen.main?.visibleFrame ?? .zero
        let target = WindowLayout.windowSizing(
            visibleFrame: visible, chrome: CGSize(width: 0, height: 28)).target
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: target.width, height: target.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        win.title = appDisplayName
        win.contentView = NSHostingView(rootView: makeMainContent())
        win.isReleasedWhenClosed = false
        win.center()
        return claimMainWindow(win)
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

final class StatusMarkView: NSView {
    var onClick: (() -> Void)?
    var onRightClick: (() -> Void)?

    private let template: NSImage
    private var tinted: NSImage?
    private var tintedAppearance: NSAppearance.Name?

    init(image: NSImage, frame: NSRect) {
        template = image
        super.init(frame: frame)
        toolTip = "AIO MCP"
    }

    required init?(coder: NSCoder) {
        template = NSImage()
        super.init(coder: coder)
    }

    override var isOpaque: Bool { false }

    private static func tint(_ image: NSImage, _ color: NSColor) -> NSImage {
        let out = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        out.isTemplate = false
        return out
    }

    override func draw(_ dirtyRect: NSRect) {
        let name = effectiveAppearance.name
        if tinted == nil || tintedAppearance != name {
            var ink = NSColor.black
            effectiveAppearance.performAsCurrentDrawingAppearance { ink = .labelColor }
            tinted = Self.tint(template, ink)
            tintedAppearance = name
        }
        let side = min(template.size.width, bounds.width)
        let rect = NSRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2,
                          width: side, height: side)
        tinted?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                     respectFlipped: true, hints: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightClick?()
        } else {
            onClick?()
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        onRightClick?()
    }
}

#if !AIO_WINDOW_TESTING
@main
struct AIOMCPManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(appDisplayName, id: AppDelegate.mainWindowIdentifier) {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 820)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
    }
}
#endif
