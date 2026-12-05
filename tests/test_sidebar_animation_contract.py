#!/usr/bin/env python3
"""Regression contract: sidebar is fixed visible, no collapse toggle.

2026-12-05: 收起侧栏功能移除——侧栏固定展开，顶部只保留返回/主页两颗原生
toolbar 项；系统 sidebar toggle 在窗口层隐藏，不参与布局与全屏逻辑。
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
        self.assertIn("SidebarToggleRemover", self.text)
        self.assertIn("com.apple.SwiftUI.navigationSplitView.toggleSidebar", self.text)
        self.assertIn("NSToolbar.willAddItemNotification", self.text)
        self.assertIn("DispatchQueue.main.async { self?.removeIfNeeded() }", self.text)
        self.assertNotIn("aio.toolbar.sidebar", self.text)

    def test_back_home_are_native_toolbar_items(self):
        self.assertIn("ToolbarItem(placement: .navigation)", self.text)
        self.assertNotIn("SidebarOverlayToggle", self.text)
        self.assertNotIn(".sharedBackgroundVisibility(.hidden)", self.text)

    def test_sidebar_width_remains_resizable(self):
        self.assertIn(".navigationSplitViewColumnWidth(min: 240, ideal: 264, max: 360)", self.text)

    def test_window_min_width_is_not_counted_twice_by_split_view(self):
        # 真机实测：根 frame(minWidth:1100) 会被当成详情列下限。
        # 总最小尺寸改由整个 contentView 的宽高约束承担。
        self.assertNotIn(".frame(minWidth: 1100, idealWidth: 1100", self.text)
        self.assertIn("installMinimumContentConstraints(window)", self.text)
        self.assertIn(".frame(minWidth: 800, maxWidth: .infinity)", self.text)

    def test_mode_uses_official_liquid_glass_effect(self):
        self.assertIn("private struct GlassSegmented: View", self.text)
        self.assertIn("GlassEffectContainer(spacing: 4)", self.text)
        self.assertIn(".glassEffect(.regular.tint(Brand.blue).interactive()", self.text)
        self.assertIn(".glassEffectID(\"selected-segment\", in: selectionGlass)", self.text)
        self.assertIn(".glassEffect(.regular.interactive(), in: Capsule(style: .continuous))", self.text)
        self.assertNotIn("Picker(T(\"policy.mode\"), selection: userSelection)", self.text)
        self.assertNotIn("NSSegmentedControl(labels:", self.text)

    def test_fullscreen_constraints_are_deferred_until_animation_ends(self):
        self.assertIn("windowWillEnterFullScreen", self.text)
        self.assertIn("setMinimumConstraintsActive(false, window: window)", self.text)
        self.assertIn("NSWindow.willEnterFullScreenNotification", self.text)
        self.assertIn("DispatchQueue.main.asyncAfter(deadline: .now() + 0.45)", self.text)
        self.assertIn("!Self.windowIsResizing", self.text)

    def test_call_table_header_and_rows_share_columns(self):
        self.assertIn("let ratios: [CGFloat] = [0.29, 0.22, 0.09, 0.10, 0.18, 0.12]", self.text)
        self.assertIn("Text(T(\"col.result\")).frame(width: cols.result, alignment: .leading)", self.text)
        self.assertIn("Text(T(\"col.time\")).frame(width: cols.time, alignment: .leading)", self.text)
        self.assertIn(".frame(width: columns.client, alignment: .leading)", self.text)

    def test_ide_icon_keys_are_registered_and_bundled(self):
        for key in ("trae", "workbuddy", "kimi", "qodercn", "qoder",
                    "minimax", "zcode", "t3code", "doubao"):
            self.assertTrue((ROOT / "gui" / "Resources" / f"ide-{key}.png").is_file(),
                            f"missing ide-{key}.png")
        self.assertIn('"qodercn": loadBundledPNG("ide-qodercn")', self.text)
        self.assertIn('"qoder": loadBundledPNG("ide-qoder-intl")', self.text)
        build = (ROOT / "build_gui.sh").read_text(encoding="utf-8")
        self.assertIn("qodercn", build)
        self.assertIn("qoder-intl", build)

    def test_menubar_icon_is_template_and_has_menu(self):
        app = (ROOT / "gui" / "AIOMCPManagerApp.swift").read_text(encoding="utf-8")
        self.assertIn("NSStatusBar.system.statusItem", app)
        self.assertIn("image.isTemplate = true", app)
        self.assertIn("a.windingRule = .evenOdd", app)
        self.assertIn("item.menu = menu", app)
        self.assertIn("打开 AIO MCP", app)

    def test_oauth_waiting_and_activation_refresh_exist(self):
        self.assertIn("@State private var awaitingOAuth = false", self.text)
        self.assertIn("NSWorkspace.shared.open(url)", self.text)
        self.assertIn("oauth?.state", self.text)
        self.assertIn("NSApplication.didBecomeActiveNotification", self.text)
        self.assertIn("if awaitingOAuth {\n                awaitingOAuth = false\n                onChanged()\n            }", self.text)


if __name__ == "__main__":
    unittest.main()
