#!/usr/bin/env python3
"""Regression contract: sidebar is fixed visible, no collapse toggle.

2026-12-05: 收起侧栏功能移除——侧栏固定展开，系统 sidebar toggle 在窗口层隐藏。
2026-12-06: 返回/主页移到侧栏顶部，详情列不再用全局 toolbar 占位。
"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SWIFT = ROOT / "gui" / "AIOMCPManager.swift"


class SidebarContractTests(unittest.TestCase):
    def setUp(self):
        self.text = SWIFT.read_text(encoding="utf-8")

    def test_sidebar_is_always_visible(self):
        self.assertIn("NavigationSplitView(columnVisibility: .constant(.all))", self.text)
        self.assertNotIn("private var sidebarVisibility", self.text)

    def test_sidebar_toggle_is_removed(self):
        # 2026-12-06：改用纯 SwiftUI 的 toolbar(removing:) 去掉系统侧栏开关。
        self.assertIn(".toolbar(removing: .sidebarToggle)", self.text)
        self.assertNotIn("SidebarToggleRemover", self.text)
        self.assertNotIn("com.apple.SwiftUI.navigationSplitView.toggleSidebar", self.text)
        self.assertNotIn("aio.toolbar.sidebar", self.text)

    def test_back_lives_in_sidebar_not_detail_toolbar(self):
        start = self.text.index("private var sidebar: some View {")
        end = self.text.index("/// 侧栏导航圆钮", start)
        sidebar = self.text[start:end]
        self.assertIn('identifier: "aio.toolbar.back"', sidebar)
        # 2026-12-07 用户裁定：顶部只保留返回钮，首页钮删除（回首页改点侧栏标题）。
        self.assertNotIn('identifier: "aio.toolbar.home"', sidebar)
        self.assertIn("{ goBack() }", sidebar)
        self.assertNotIn(".toolbar {", self.text)
        # 2026-12-06：取消 NavigationStack 的 push/pop，MCP→首页与 MCP↔MCP 同款（瞬时复原）。
        self.assertNotIn("NavigationStack {", self.text)
        self.assertNotIn("navigationDestination(isPresented:", self.text)
        self.assertIn("let isHome = (selected ?? HomeKey.id) == HomeKey.id", self.text)
        self.assertIn(".allowsHitTesting(isHome)", self.text)
        self.assertNotIn(".toolbar(.hidden)", self.text)
        self.assertNotIn("for: .navigationBar", self.text)
        self.assertNotIn("SidebarOverlayToggle", self.text)
        self.assertNotIn(".sharedBackgroundVisibility(.hidden)", self.text)

    def test_sidebar_width_is_locked_at_default(self):
        # 2026-12-07 用户令：侧栏宽度锁定为默认宽度 264，不再可拖拽。
        self.assertIn(".navigationSplitViewColumnWidth(min: 264, ideal: 264, max: 264)", self.text)

    def test_window_min_width_is_not_counted_twice_by_split_view(self):
        # 真机实测：根 frame(minWidth:1100) 会被当成详情列下限。
        # 总最小尺寸改由整个 contentView 的宽高约束承担。
        self.assertNotIn(".frame(minWidth: 1100, idealWidth: 1100", self.text)
        self.assertIn("installMinimumContentConstraints(window)", self.text)
        self.assertIn(".frame(minWidth: 800, maxWidth: .infinity)", self.text)

    def test_mode_uses_animated_liquid_glass_segment(self):
        self.assertIn("private struct GlassSegmented: View", self.text)
        self.assertIn("matchedGeometryEffect(id: \"mode-selection\", in: selectionGlass)", self.text)
        self.assertIn("withAnimation(Motion.spring(duration: 0.34, bounce: 0.24))", self.text)
        # 2026-12-06 用户令：界面动画统一 0.9× 播放（时长 ÷ 0.9），曲线与关键帧不变。
        self.assertIn("enum Motion", self.text)
        self.assertIn("static let speed: Double = 0.9", self.text)
        self.assertIn("base / speed", self.text)
        self.assertIn("Motion.smooth(0.22)", self.text)
        self.assertIn("Motion.easeInOut(0.15)", self.text)
        self.assertIn("Motion.easeOut(0.26)", self.text)
        self.assertIn("delay(Motion.scaled(0.05))", self.text)
        # 窗口全屏/最小化切换独立守 150–250ms，不套 0.9× 界面倍速。
        self.assertIn("WindowLayout.frameAnimationDuration(", self.text)
        self.assertNotIn("Motion.frame", self.text)
        self.assertIn(".glassEffect(.regular.interactive(), in: Capsule(style: .continuous))", self.text)
        # 失焦时选中段必须退成灰色。
        self.assertIn(".tint(activeState == .key ? Brand.blue : Color.gray)", self.text)
        self.assertNotIn("Picker(T(\"policy.mode\"), selection: userSelection)", self.text)
        self.assertNotIn("NSSegmentedControl(labels:", self.text)

    def test_refresh_pauses_during_window_animations(self):
        self.assertIn("enum RefreshGate", self.text)
        self.assertIn("!RefreshGate.isPaused", self.text)
        self.assertIn("NSWindow.didResizeNotification", self.text)
        self.assertIn("setMinimumConstraintsActive(!tiledNow, window: window)", self.text)
        app = (ROOT / "gui" / "AIOMCPManagerApp.swift").read_text(encoding="utf-8")
        self.assertIn("w.isOpaque = true", app)
        self.assertIn("w.backgroundColor = .windowBackgroundColor", app)

    def test_limit_picker_is_compact_and_uniform(self):
        self.assertIn(".frame(width: 92)", self.text)
        self.assertNotIn(".frame(width: 112)", self.text)
        self.assertIn('.font(.system(size: 12, weight: .medium, design: .monospaced))', self.text)

    def test_tool_description_has_no_arrow_placeholder(self):
        self.assertIn("// 描述固定在第二行并占满整行", self.text)
        self.assertNotIn("Image(systemName: expandedToolDescriptions.contains(t.name)", self.text)

    def test_unidentified_clients_use_app_intent_icon(self):
        self.assertIn('private static let unidentifiedIcon: NSImage? = loadBundledPNG("appintent")', self.text)
        self.assertNotIn('Image(systemName: "questionmark.app.dashed")', self.text)
        self.assertTrue((ROOT / "gui" / "Resources" / "appintent.png").is_file())

    def test_fullscreen_constraints_are_deferred_until_animation_ends(self):
        self.assertIn("windowWillEnterFullScreen", self.text)
        self.assertIn("setMinimumConstraintsActive(false, window: window)", self.text)
        self.assertIn("NSWindow.willEnterFullScreenNotification", self.text)
        # 退出全屏只恢复约束，不再追加第二次回缩，避免两段式动画。
        self.assertIn("windowDidExitFullScreen", self.text)
        self.assertIn("restoreMinimumConstraintsIfNeeded(window)", self.text)
        self.assertNotIn("scheduleReset(requireUntiled: false", self.text)
        self.assertIn("!Self.windowIsResizing", self.text)

    def test_window_fallback_to_minimum_actually_interpolates(self):
        # 回落到最小尺寸必须走 setFrame（连续插值），不能用 setContentSize。
        # 实测（同一窗口、on-screen、同样 0.32s 动画上下文）：
        #   setContentSize：60 次采样只有 2 个不同高度，单帧直跳 545pt → 硬跳；
        #   setFrame      ：60 次采样 27 个不同高度，帧间最大 55pt → 连续过渡。
        self.assertIn("private func animateToMinimumSize(_ window: NSWindow)", self.text)
        self.assertIn("window.animator().setFrame(target, display: true)", self.text)
        self.assertNotIn("window.animator().setContentSize(", self.text)
        # 目标 frame 以中心为锚：四边同时内收，不再顶左固定、只收右下。
        self.assertIn("WindowLayout.centeredFrame(in: frame, targetSize: targetSize)", self.text)
        self.assertNotIn("y: frame.maxY - newHeight", self.text)
        # 单一动画事务统一时长与曲线；各边位移不同，但起止时间一致。
        # 2026-12-06：时长改为按位移在 150–250ms 间自适应，连续触发以代次丢弃旧回调。
        self.assertIn("NSAnimationContext.runAnimationGroup { ctx in", self.text)
        self.assertIn("let duration = WindowLayout.frameAnimationDuration(", self.text)
        self.assertIn("ctx.duration = duration", self.text)
        self.assertIn("guard let window, !window.styleMask.contains(.fullScreen) else { return }", self.text)
        self.assertIn("ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)", self.text)
        self.assertIn("RefreshGate.pause(duration + 0.15)", self.text)
        self.assertIn("self.frameAnimationGeneration == generation", self.text)
        # 连续快速触发：clickCount 会累加到 4、6…，只看 == 2 会丢后续双击。
        self.assertIn("event.clickCount % 2 == 0", self.text)
        # 在飞期间再触发，以在飞目标作为逻辑当前帧，保证奇偶次切换方向正确。
        self.assertIn("current: frameAnimationTarget ?? window.frame", self.text)
        # 半屏拉出偶发不回落 + 卡顿：拖动开始即作废在飞动画，等系统收尾后再回落。
        self.assertIn("windowWillStartLiveResize", self.text)
        self.assertIn("invalidateFrameAnimation()", self.text)
        self.assertIn(".now() + 0.22", self.text)
        self.assertNotIn("scheduleReset(requireUntiled: true, delay: 0.25)", self.text)

    def test_call_table_header_and_rows_share_columns(self):
        self.assertIn("let ratios: [CGFloat] = [0.29, 0.22, 0.09, 0.10, 0.18, 0.12]", self.text)
        # 列头统一「标题 + 冒号」，且与数据行共用同一组比例列。
        self.assertIn('Text(T("col.result") + T("label_colon"))', self.text)
        self.assertIn('Text(T("col.time") + T("label_colon"))', self.text)
        self.assertIn(".frame(width: cols.result, alignment: .leading)", self.text)
        self.assertIn(".frame(width: cols.time, alignment: .leading)", self.text)
        self.assertIn(".frame(width: columns.client, alignment: .leading)", self.text)

    def test_ide_icon_keys_are_registered_and_bundled(self):
        for key in ("trae", "workbuddy", "kimi", "qodercn", "qoder",
                    "minimax", "zcode", "t3code", "doubao", "qwen", "xcode"):
            self.assertTrue((ROOT / "gui" / "Resources" / f"ide-{key}.png").is_file(),
                            f"missing ide-{key}.png")
            # 图标本体裁边版：运行时按 -trim 加载，缺失会回退成更小的原图。
            self.assertTrue((ROOT / "gui" / "Resources" / f"ide-{key}-trim.png").is_file(),
                            f"missing ide-{key}-trim.png")
        self.assertIn('"qodercn": loadBundledPNG("ide-qodercn-trim")', self.text)
        self.assertIn('"qoder": loadBundledPNG("ide-qoder-trim")', self.text)
        self.assertIn('"qwen": loadBundledPNG("ide-qwen-trim")', self.text)
        self.assertIn('"xcode": loadBundledPNG("ide-xcode-trim")', self.text)
        # 夜间版同样走裁边资源。
        self.assertIn('loadBundledPNG("ide-trae-dark-trim")', self.text)
        build = (ROOT / "build_gui.sh").read_text(encoding="utf-8")
        # 通配符复制：新增 ide-*.png 不再需要手工维护清单。
        self.assertIn("for f in gui/Resources/ide-*.png; do", build)
        self.assertIn('for f in gui/Resources/*-dark.png; do', build)

    def test_menubar_icon_is_template_and_has_menu(self):
        app = (ROOT / "gui" / "AIOMCPManagerApp.swift").read_text(encoding="utf-8")
        # 2026-12-06：MenuBarExtra 在 macOS 27 会给标签套白色底，回退 NSStatusItem 透明模板图。
        self.assertIn("NSStatusBar.system.statusItem", app)
        self.assertNotIn("MenuBarExtra {", app)
        # 菜单栏图标必须由 App 图标同源矢量渲染成单色模板，不再手画近似形状。
        self.assertIn("ImageRenderer(content: AIOMMark(size: 18, monochrome: true))", app)
        self.assertIn("image.isTemplate = true", app)
        # 2026-12-07：改为自绘视图——左键直接开窗，右键才弹菜单；不再常驻 item.menu
        # （macOS 27 会给挂菜单的自定义图像状态项加玻璃底）。
        self.assertIn("item.view = view", app)
        self.assertNotIn("item.menu = menu", app)
        self.assertIn("打开 AIO MCP", app)
        self.assertIn("var monochrome: Bool = false", self.text)

    def test_oauth_waiting_and_activation_refresh_exist(self):
        self.assertIn("@State private var awaitingOAuth = false", self.text)
        self.assertIn("NSWorkspace.shared.open(url)", self.text)
        self.assertIn("oauth?.state", self.text)
        self.assertIn("NSApplication.didBecomeActiveNotification", self.text)
        self.assertIn("if awaitingOAuth {\n                awaitingOAuth = false\n                onChanged()\n            }", self.text)


if __name__ == "__main__":
    unittest.main()
