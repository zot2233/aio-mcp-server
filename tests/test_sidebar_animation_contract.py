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


if __name__ == "__main__":
    unittest.main()
