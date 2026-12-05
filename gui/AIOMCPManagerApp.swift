import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?

    private func configureWindow(_ w: NSWindow) {
        // AX 自动化按窗口标题定位：标题栏视觉隐藏，但 AX 标题必须非空。
        if w.title.isEmpty { w.title = appDisplayName }
        if w.frame.height > 1000 || w.frame.width > 1600 {
            w.setContentSize(NSSize(width: 1100, height: 760))
            w.center()
        }
        // 不透明窗口：半透明窗口在分屏/全屏动画时每帧都要整窗重合成，明显掉帧。
        w.isOpaque = true
        w.backgroundColor = .windowBackgroundColor
        w.titlebarAppearsTransparent = true
        // 全尺寸内容 + 透明标题栏：工具栏回到详情列；内容再用顶部内距避开红绿灯区。
        w.styleMask.insert(.fullSizeContentView)
        // 隐藏标题栏文字：应用名由侧栏首行承载。
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        w.hasShadow = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenuBarIcon()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if NSApp.windows.isEmpty { self.createFallbackWindow() }
            for w in NSApp.windows {
                self.configureWindow(w)
                w.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func installMenuBarIcon() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            // 与 App 图标同源的 A/I/O 矢量轮廓渲染成单色模板：系统按菜单栏明暗自动反色。
            let renderer = ImageRenderer(content: AIOMMark(size: 18, monochrome: true))
            renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
            if let image = renderer.nsImage {
                image.isTemplate = true
                image.size = NSSize(width: 18, height: 18)
                button.image = image
            }
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "AIO MCP"
        }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "打开 AIO MCP", action: #selector(openMainWindow), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 AIO MCP", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        for entry in menu.items where entry.action == #selector(openMainWindow) {
            entry.target = self
        }
        item.menu = menu
        statusItem = item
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
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        win.title = appDisplayName
        win.contentView = NSHostingView(rootView: ContentView())
        win.center()
        configureWindow(win)
        win.makeKeyAndOrderFront(nil)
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
        .defaultSize(width: 1100, height: 760)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
    }
}
