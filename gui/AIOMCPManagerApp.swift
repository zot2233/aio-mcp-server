import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private func configureWindow(_ w: NSWindow) {
        if w.frame.height > 1000 || w.frame.width > 1600 {
            w.setContentSize(NSSize(width: 1100, height: 760))
            w.center()
        }
        w.isOpaque = false
        w.backgroundColor = .clear
        w.titlebarAppearsTransparent = true
        // 全尺寸内容 + 透明标题栏：工具栏回到详情列；内容再用顶部内距避开红绿灯区。
        w.styleMask.insert(.fullSizeContentView)
        // 隐藏标题栏文字：应用名由侧栏首行承载。
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        w.hasShadow = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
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
