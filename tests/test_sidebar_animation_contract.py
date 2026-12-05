#!/usr/bin/env python3
"""Regression contract: sidebar visibility changes must not animate.

The system split-view transition reflows the dashboard during its animation;
previous attempts to override its curve produced a second competing transition.
Use a transaction with animations disabled when AppKit writes the binding.
"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SWIFT = ROOT / "gui" / "AIOMCPManager.swift"


class SidebarAnimationContractTests(unittest.TestCase):
    def setUp(self):
        self.text = SWIFT.read_text(encoding="utf-8")

    def test_visibility_binding_disables_animations(self):
        self.assertIn("private var sidebarVisibility", self.text)
        self.assertIn("transaction.disablesAnimations = true", self.text)
        self.assertIn("withTransaction(transaction)", self.text)
        self.assertIn("NavigationSplitView(columnVisibility: sidebarVisibility)", self.text)

    def test_no_competing_curve_is_added(self):
        self.assertNotIn(".animation(.easeOut(duration: 0.18), value: columnVisibility)", self.text)
        self.assertNotIn(".animation(nil, value: columnVisibility)", self.text)

    def test_single_custom_sidebar_toggle(self):
        # 2026-12-05：系统侧栏钮与自绘返回/主页圆径和中线不一致，改为同一套
        # toolbarCircleButton 自绘；窗口层移除系统 item，避免两套侧栏控制入口。
        # SwiftUI 的 .toolbar(removing: .sidebarToggle) 在 hiddenTitleBar 下不生效，
        # 因此用 AppKit 的 removeItem(withItemIdentifier: .toggleSidebar) 兜底。
        self.assertIn("SidebarOverlayToggle", self.text)
        self.assertIn("aioToggleSidebar", self.text)
        self.assertIn("com.apple.SwiftUI.navigationSplitView.toggleSidebar", self.text)

    def test_window_min_width_is_not_counted_twice_by_split_view(self):
        # 真机实测：根 frame(minWidth:1100) 会被当成详情列下限，展开侧栏后
        # 窗口 1100→1368。总最小尺寸改由 NSWindow.contentMinSize 承担。
        self.assertNotIn(".frame(minWidth: 1100, idealWidth: 1100", self.text)
        self.assertIn("window.contentMinSize = WindowLayout.minimumContentSize", self.text)
        self.assertIn(".frame(minWidth: 800, maxWidth: .infinity)", self.text)


if __name__ == "__main__":
    unittest.main()
