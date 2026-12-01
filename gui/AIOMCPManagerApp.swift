import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private func dbg(_ s: String) {
        let line = "\(Date()) \(s)\n"
        if let data = line.data(using: .utf8) {
            let url = URL(fileURLWithPath: "/tmp/aio-gui-debug.log")
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        dbg("didFinishLaunching")
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            self.dbg("windows=\(NSApp.windows.count)")
            if NSApp.windows.isEmpty {
                let win = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                    backing: .buffered, defer: false)
                win.title = "All-in-One MCP"
                win.contentView = NSHostingView(rootView: ContentView())
                win.center()
                win.makeKeyAndOrderFront(nil)
                self.dbg("created window visible=\(win.isVisible)")
            }
            for w in NSApp.windows {
                w.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

@main
struct AIOMCPManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("All-in-One MCP") {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1000, height: 640)
    }
}
