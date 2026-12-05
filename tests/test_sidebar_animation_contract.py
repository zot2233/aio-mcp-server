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

    def test_native_toolbar_toggle(self):
        # 2026-12-05：改回系统原生工具栏。侧栏钮用 NavigationSplitView 自带按钮，
        # 返回/主页用原生 ToolbarItem；不再自绘、不自己算坐标、不移除系统 item。
        self.assertNotIn("SidebarOverlayToggle", self.text)
        self.assertNotIn("aioToggleSidebar", self.text)
        self.assertNotIn("com.apple.SwiftUI.navigationSplitView.toggleSidebar", self.text)
        self.assertNotIn(".toolbar(removing: .sidebarToggle)", self.text)
        self.assertIn("ToolbarItem(placement: .navigation)", self.text)


if __name__ == "__main__":
    unittest.main()
