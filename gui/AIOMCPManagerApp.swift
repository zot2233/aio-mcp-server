import SwiftUI
import AppKit
import ServiceManagement

/// 主窗口打开/恢复时的纯几何修正。只在顶部拖动区域不足以抓取时移动窗口，
/// 不改变尺寸；屏幕内且标题栏可抓的 frame 必须逐点保持不变。
enum MainWindowVisibility {
    static let dragWidth: CGFloat = 220
    static let dragHeight: CGFloat = 28

    static func adjustedFrame(_ frame: CGRect, visibleFrames: [CGRect]) -> CGRect {
        let screens = visibleFrames.filter { $0.width > 0 && $0.height > 0 }
        guard !screens.isEmpty else { return frame }
        // 任一屏幕已有完整可拖动区域就不动，避免跨屏窗口被强行拉回主屏。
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
                // 窗口比屏幕宽时仍把左上角拖动区留在屏内。
                result.origin.x = clamp(frame.minX, screen.minX,
                                        screen.maxX - requiredWidth)
            }
        }
        if !hasUsableTopEdge(frame, in: screen) {
            if frame.height <= screen.height {
                result.origin.y = clamp(frame.minY, screen.minY, screen.maxY - frame.height)
            } else {
                // 窗口比屏幕高时顶边对齐 visibleFrame.maxY，确保标题栏仍可拖动。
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
    /// 菜单栏模板图标：由 SwiftUI ImageRenderer 渲染 AIOMMark，模板色随系统明暗自动反色。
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
    /// orderOut 后 canBecomeMain 会变为 false；引用与 identifier 才是窗口仍存在的依据。
    private var mainWindow: NSWindow?
    private weak var originalMainWindowDelegate: NSWindowDelegate?
    /// 测试可替换内容工厂，避免为验证窗口生命周期而启动 hub 或创建真实 ContentView。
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
        // 只转发 NSWindowDelegate 回调；NSApplicationDelegate 方法不受影响。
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

    /// 只在首次发现系统已经创建的 WindowGroup 时用 canBecomeMain 找窗口；
    /// 已记录的窗口即使 orderOut 隐藏，也直接复用，不以可见性判断存在。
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

    /// - Parameter targetFrame: 开窗目标 frame（主屏口径，由 `WindowLayout.presentedFrame` 一次算定）。
    private func configureWindow(_ w: NSWindow, targetFrame: CGRect) {
        // AX 自动化按窗口标题定位：标题栏视觉隐藏，但 AX 标题必须非空。
        if w.title.isEmpty { w.title = appDisplayName }
        // 2026-12-13 审查 C13：按屏幕可用区域计算内容尺寸。原实现只在
        // 「高>1000 或 宽>1600」时缩到 1100×820——小屏上 820 高仍可能超出
        // 可见区，窗口底部出屏。改为用 WindowLayout.contentSize 统一裁决。
        // 2026-12-13 复审 R7：与最小约束共用 WindowLayout.windowSizing 同一口径。
        // 2026-12-13 复审 P3：尺寸与位置都由主屏口径一次算定，不再 `w.center()`——
        // center() 按「窗口当前所在屏」居中，正是第一次从菜单栏打开、窗口还在随航副屏时
        // 被 1164×802 压成矮窗的来源（第二次打开才回到 1100×820）。
        if !w.styleMask.contains(.fullScreen) {
            let chrome = CGSize(width: max(0, w.frame.width - w.contentLayoutRect.width),
                                height: max(0, w.frame.height - w.contentLayoutRect.height))
            if abs(w.frame.width - targetFrame.width) > 1
                || abs(w.frame.height - targetFrame.height) > 1 {
                w.setContentSize(NSSize(width: max(1, targetFrame.width - chrome.width),
                                        height: max(1, targetFrame.height - chrome.height)))
            }
            if w.frame.origin != targetFrame.origin {
                w.setFrameOrigin(targetFrame.origin)
            }
        }
        // 2026-12-12 用户令：窗口改回非不透明 + 清空底色，侧栏才能取到系统侧栏材质
        //（27 SDK 液态玻璃，与「备忘录」同源）。窗口已固定尺寸、禁缩放/全屏，
        // 早先「动画期整窗重合成掉帧」的前提不再成立；详情列自行铺不透明底。
        w.isOpaque = false
        w.backgroundColor = .clear
        w.titlebarAppearsTransparent = true
        // 全尺寸内容 + 透明标题栏：导航按钮在侧栏内；内容按安全区设置顶部边距。
        w.styleMask.insert(.fullSizeContentView)
        // 隐藏标题栏文字：应用名由侧栏首行承载。
        w.titleVisibility = .hidden
        w.titlebarSeparatorStyle = .none
        w.hasShadow = true
        // 2026-12-11 用户令：去掉全屏模式、不准缩放，窗口固定 1100×820。
        // - 摘掉 .resizable：没有绿色缩放钮、不能拖边改尺寸；
        // - fullScreenNone：⌃⌘F、双击标题栏、绿色钮都进不了全屏；
        // - 顺手藏掉绿色钮（有些系统版本即使不可缩放仍会显示它）。
        // 固定尺寸还有一个副作用是好的：窗口不会再触发 SwiftUI 重建 toolbar，
        // 系统侧栏开关钮（com.apple.SwiftUI.navigationSplitView.toggleSidebar）不会因此回来。
        w.styleMask.remove(.resizable)
        w.collectionBehavior.remove(.fullScreenPrimary)
        w.collectionBehavior.insert(.fullScreenNone)
        // 2026-12-12 用户令：三灯要齐。实测取消隐藏后系统确实会画出第三颗灯
        //（窗口内 x110–137 / y18–45 px，28×28 px = 14×14 pt），但因窗口不可缩放，
        // 它是 enabled=false 的灰色禁用态（最暗 #A4A4A7），不是绿色。
        w.standardWindowButton(.zoomButton)?.isHidden = false
        // 2026-12-11 用户令：系统侧栏开关钮（号志「Hide Sidebar」）不许再出现。
        // 只摘 item 会在窗口重新成为 key 时被 SwiftUI 重插（实测会回来）；把整条 toolbar
        // 隐藏后实测多轮激活/失活都不再出现，也不影响内容布局对齐（侧栏与详情同幅上移）。
        // 另保留 removeSidebarToggle 的按标识摘除 + 事件兜底，防以后 SwiftUI 把 toolbar 重新显示。
        w.toolbar?.isVisible = false
    }

    /// 2026-12-07：侧栏固定展开，不再保留系统侧栏钮。
    /// 2026-12-11 用户令：这个钮必须彻底消失、不许再出现；下面按标识摘除并加事件兜底。
    /// `.toolbar(removing: .sidebarToggle)` 在 hiddenTitleBar 下不生效，SwiftUI 仍会往窗口
    /// toolbar 里插 `com.apple.SwiftUI.navigationSplitView.toggleSidebar`（label "Hide Sidebar"）。
    /// 这里按标识前缀（小写包含 togglesidebar）摘除；窗口成为 key、缩放结束、退出全屏后
    /// SwiftUI 可能重新插入，所以这些事件后再摘一次。窗口已改为固定尺寸、禁用全屏（见
    /// configureWindow），正常情况下只在建窗时插一次。
    private func removeSidebarToggle(retries: Int = 8) {
        for w in NSApp.windows {
            guard let toolbar = w.toolbar else { continue }
            for item in toolbar.items.reversed()
            where item.itemIdentifier.rawValue.lowercased().contains("togglesidebar") {
                if let idx = toolbar.items.firstIndex(of: item) {
                    toolbar.removeItem(at: idx)
                }
            }
            // SwiftUI 若把 toolbar 重新显示出来，连 bar 一起藏回去（否则 item 会随之再出现）。
            if toolbar.isVisible { toolbar.isVisible = false }
        }
        guard retries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.removeSidebarToggle(retries: retries - 1)
        }
    }

    /// F-05（2026-12-22）：退出时清掉本 App 写入且仍留在剪贴板的敏感值（对齐 secretcli 侧纪律）
    func applicationWillTerminate(_ notification: Notification) {
        SensitivePasteGuard.shared.clearOwn()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 外观核对钩子：AIO_APPEARANCE=light|dark 强制本 app 外观，只用于浅色/深色逐项核对。
        // 不设该环境变量时完全跟随系统，行为与此前一致。
        if let appearance = ProcessInfo.processInfo.environment["AIO_APPEARANCE"]?.lowercased() {
            switch appearance {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            default: break
            }
        }
        // 2026-12-08：定位为 always-on 中转站的菜单栏常驻体。
        // .accessory = 无 Dock 图标、不进 ⌘Tab，只有 menubar 图标；启动不弹主窗口。
        NSApp.setActivationPolicy(.accessory)
        installMenuBarIcon()
        removeSidebarToggle()
        // 侧栏开关钮的兜底摘除：SwiftUI 在窗口状态变化后会重插该 item。
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification,
                     NSWindow.didEndLiveResizeNotification,
                     NSWindow.didExitFullScreenNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // F-04（2026-12-22）：queue:.main 闭包体包 Task{@MainActor}，消除并发警告
                //（严格并发模式下为错误）；运行期主线程语义不变。
                Task { @MainActor [weak self] in
                    self?.removeSidebarToggle(retries: 2)
                }
            }
        }
        registerLoginItem()
        // 自动化核对钩子：AIO_OPEN_WINDOW=1 启动即打开主窗口。
        // 菜单栏图标是自绘视图，AXPress 点不动，无头核对时用它进入界面。
        if ProcessInfo.processInfo.environment["AIO_OPEN_WINDOW"] == "1" {
            DispatchQueue.main.async { [weak self] in self?.openMainWindow() }
        }
    }

    /// 2026-12-10：开机自启。SMAppService 主应用登录项，系统设置→通用→登录项可关。
    /// 结果写探针日志 ~/Library/Logs/AIOMCPManager.log，无界面也能排障。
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

    /// 关掉主窗口不退出：中转站要一直在线，menubar 图标本身即在线状态。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 菜单栏入口：自绘视图，绕开 macOS 27 给自定义图像状态按钮自动加的玻璃底。
    /// 左键直接打开主窗口（唯一打开路径），右键只弹退出，不再放「打开」项。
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

    /// 右键菜单：自绘视图没有 button.menu，直接在视图下方弹出。
    private func showStatusMenu() {
        guard let menu = statusMenu, let view = statusItem?.view else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    private func presentMainWindow(_ w: NSWindow) {
        claimMainWindow(w)
        // 2026-12-13 复审 P3：先把「窗口该落在哪块屏」定下来（=主屏），
        // 再按主屏可见区一次算出尺寸与位置。原实现先 configureWindow（此刻 w.screen
        // 还是随航副屏 1164×802，内容被压到约 760 高），之后才搬主屏，尺寸不复算。
        let primaryVisible = NSScreen.screens.first?.visibleFrame
            ?? (w.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let chrome = CGSize(width: max(0, w.frame.width - w.contentLayoutRect.width),
                            height: max(0, w.frame.height - w.contentLayoutRect.height))
        let targetFrame = WindowLayout.presentedFrame(frame: w.frame,
                                                      primaryVisible: primaryVisible,
                                                      chrome: chrome)
        configureWindow(w, targetFrame: targetFrame)
        // 显示前先摘一次侧栏开关钮，避免窗口弹出来时它先闪一下。
        removeSidebarToggle(retries: 0)
        if !w.styleMask.contains(.fullScreen) {
            // 同步执行一次；不做延迟 setFrame，避免覆盖用户随后的移动或缩放。
            let screens = visibleFrames?() ?? NSScreen.screens.map(\.visibleFrame)
            let safeFrame = MainWindowVisibility.adjustedFrame(w.frame,
                                                               visibleFrames: screens)
            if safeFrame != w.frame { w.setFrame(safeFrame, display: true) }
        }
        if w.isMiniaturized { w.deminiaturize(nil) }
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func openMainWindow() {
        // 恒为 .accessory：切回 .regular 会让 Dock 图标重新冒出来，违背菜单栏常驻定位。
        // 主窗口只在点菜单栏图标时出现，关掉即回后台，进程与菜单栏图标不消失。
        NSApp.setActivationPolicy(.accessory)
        let window = resolveMainWindow()
        presentMainWindow(window)
        // 2026-12-11 用户令：侧栏开关钮不许出现。建窗后 SwiftUI 可能晚一点才插入该 item，
        // 这里把重试窗口拉长到 5 秒，确保它被摘掉；窗口显示前的第一次摘除在 presentMainWindow 内。
        removeSidebarToggle(retries: 10)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 菜单栏是唯一入口，⌘Tab / Dock 里都没有本 app，重开一律走 openMainWindow。
    /// 返回 false 阻止系统在 delegate 之后再创建一个新的 WindowGroup 实例。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return false
    }

    private func createFallbackWindow() -> NSWindow {
        // 正常 SwiftUI WindowGroup 已建窗时不重复创建；关窗后仍复用同一实例。
        // 菜单栏状态项自身也有窗口（每块屏一个），不能用 windows.isEmpty 判空。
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
        // 关闭钮/⌘W 只收起窗口，不销毁不退出；中转站常驻由窗口委托兜住。
        win.isReleasedWhenClosed = false
        win.center()
        return claimMainWindow(win)
    }
}

extension AppDelegate: NSWindowDelegate {
    /// 红点与 ⌘W 一律降级为「藏到后台」：窗口留着，menubar 图标继续代表在线。
    /// 真退出只走菜单栏右键「退出 AIO MCP」。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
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

#if !AIO_WINDOW_TESTING
@main
struct AIOMCPManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(appDisplayName, id: AppDelegate.mainWindowIdentifier) {
            // 2026-12-13：系统侧栏开关钮连默认位一起摘掉（视图树兜底见 AppDelegate）。
            ContentView()
                .toolbar(removing: .sidebarToggle)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 820)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        // 启动不呈现窗口：本 app 是菜单栏常驻体，主窗口由 createFallbackWindow 按需手建。
        .defaultLaunchBehavior(.suppressed)
    }
}
#endif
