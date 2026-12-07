import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 菜单栏模板图标：由 SwiftUI ImageRenderer 渲染 AIOMMark，模板色随系统明暗自动反色。
    lazy var menuBarIcon: NSImage = {
        let renderer = ImageRenderer(content: AIOMMark(size: 18, monochrome: true))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        return image
    }()

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?

    private func configureWindow(_ w: NSWindow) {
        // AX 自动化按窗口标题定位：标题栏视觉隐藏，但 AX 标题必须非空。
        if w.title.isEmpty { w.title = appDisplayName }
        if w.frame.height > 1000 || w.frame.width > 1600 {
            w.setContentSize(NSSize(width: 1100, height: 820))
            w.center()
        }
        // 不透明窗口：半透明窗口在分屏/全屏动画时每帧都要整窗重合成，明显掉帧。
        w.isOpaque = true
        w.backgroundColor = .windowBackgroundColor
        w.titlebarAppearsTransparent = true
        // 全尺寸内容 + 透明标题栏：导航按钮在侧栏内；内容按安全区设置顶部边距。
        w.styleMask.insert(.fullSizeContentView)
        // 隐藏标题栏文字：应用名由侧栏首行承载。
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        w.hasShadow = true
    }

    /// 2026-12-07：侧栏固定展开，不再保留系统侧栏钮。
    /// `.toolbar(removing:)` 在 hiddenTitleBar 下不生效，改从窗口 toolbar 摘除；
    /// SwiftUI 的 item 标识可能带命名空间，因此按包含匹配并在窗口建好后重试几次。
    private func removeSidebarToggle(retries: Int = 8) {
        for w in NSApp.windows {
            guard let toolbar = w.toolbar else { continue }
            for item in toolbar.items.reversed()
            where item.itemIdentifier.rawValue.lowercased().contains("togglesidebar") {
                if let idx = toolbar.items.firstIndex(of: item) {
                    toolbar.removeItem(at: idx)
                }
            }
        }
        guard retries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.removeSidebarToggle(retries: retries - 1)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenuBarIcon()
        removeSidebarToggle()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if NSApp.windows.isEmpty { self.createFallbackWindow() }
            // 2026-12-07：NSApp.windows 里也有菜单栏状态项自己的窗口（每块屏一个，2560×30）。
            // 旧循环把它们一并 configureWindow → isOpaque=true + windowBackgroundColor，
            // 菜单栏图标后面因此常驻一块通栏白底。状态项窗口不能成为主窗口，按此过滤。
            for w in NSApp.windows where w.canBecomeMain {
                self.configureWindow(w)
                w.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// 菜单栏入口：自绘视图，绕开 macOS 27 给自定义图像状态按钮自动加的玻璃底。
    /// 左键直接打开主窗口，右键才弹菜单（打开/退出）。
    private func installMenuBarIcon() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let height = NSStatusBar.system.thickness
        let view = StatusMarkView(image: menuBarIcon,
                                  frame: NSRect(x: 0, y: 0, width: 30, height: height))
        view.onClick = { [weak self] in self?.openMainWindow() }
        view.onRightClick = { [weak self] in self?.showStatusMenu() }
        item.view = view
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "打开 AIO MCP", action: #selector(openMainWindow), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 AIO MCP", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        for entry in menu.items where entry.action == #selector(openMainWindow) {
            entry.target = self
        }
        statusMenu = menu
        statusItem = item
    }

    /// 右键菜单：自绘视图没有 button.menu，直接在视图下方弹出。
    private func showStatusMenu() {
        guard let menu = statusMenu, let view = statusItem?.view else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    @objc private func openMainWindow() {
        NSApp.setActivationPolicy(.regular)
        if let w = NSApp.windows.first {
            w.makeKeyAndOrderFront(nil)
        } else {
            createFallbackWindow()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 关闭最后一个窗口后，点击 Dock 或再次打开应用应恢复主窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag && sender.windows.isEmpty { createFallbackWindow() }
        return true
    }

    private func createFallbackWindow() {
        // 正常 SwiftUI WindowGroup 已建窗时不重复创建；关窗后每次重开都可再建。
        guard NSApp.windows.isEmpty else { return }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        win.title = appDisplayName
        win.contentView = NSHostingView(rootView: ContentView())
        win.center()
        configureWindow(win)
        win.makeKeyAndOrderFront(nil)
    }
}

/// 菜单栏自绘视图：自己画模板图并随菜单栏明暗取文字色，不带任何背景。
/// macOS 27 会给「自定义图像 + 系统按钮」的状态项自动加玻璃底，改用自定义视图绕开。
final class StatusMarkView: NSView {
    var onClick: (() -> Void)?
    var onRightClick: (() -> Void)?

    private let template: NSImage
    /// 按外观缓存着色结果，避免每次重绘都重新合成。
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
            // 只给已画出的图形上色，透明区域保持透明。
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

    // 左键直接打开主窗口；右键或 ⌃+左键弹菜单。按下事件先接住，等松开再触发。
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

@main
struct AIOMCPManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(appDisplayName) {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 820)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
    }
}
