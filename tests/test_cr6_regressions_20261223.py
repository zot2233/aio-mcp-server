#!/usr/bin/env python3
"""2026-12-23 CR 六项缺陷的源码契约回归（与行为测试互补）。

F-01：SensitivePasteGuard 新写入取消旧 work item，闭包捕获 expected changeCount，
      仅在 baseline 与 pasteboard.changeCount 都等于 expected 时清空并写状态。
F-02：HelpFrameBox 文案/清空变化必须发 updates，气泡层订阅并按 refreshed 刷新/隐藏。
F-03/边界：切换上游重置后重建行身份；工具列表变化时 retain 当前工具名集合。
"""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / "gui" / "AIOMCPManager.swift"
HELP = ROOT / "gui" / "HelpHover.swift"


class CR6ContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.manager = MANAGER.read_text(encoding="utf-8")
        cls.help = HELP.read_text(encoding="utf-8")

    def test_f01_sensitive_paste_guard_cancels_old_work_and_captures_expected(self):
        start = self.manager.index("final class SensitivePasteGuard")
        end = self.manager.index("// MARK: - Hub client", start)
        block = self.manager[start:end]
        write = block[block.index("func write"):block.index("func clearOwn")]
        self.assertIn("work?.cancel()", write)
        self.assertLess(write.index("work?.cancel()"), write.index("pb.clearContents()"))
        self.assertIn("let expected = pb.changeCount", write)
        self.assertIn("self.baseline == expected", write)
        self.assertIn("NSPasteboard.general.changeCount == expected", write)
        self.assertNotIn("if let b = self?.baseline", write)

    def test_f02_help_text_change_notifies_bubble_and_invalidates_snapshot(self):
        self.assertIn("let updates = PassthroughSubject<Void, Never>()", self.help)
        self.assertIn("func refreshed(_ snapshot: HoverSnapshot) -> HoverSnapshot", self.help)
        self.assertIn("texts[name] == snapshot.text", self.help)
        self.assertIn(".onReceive(box.updates)", self.manager)
        self.assertIn("let next = box.refreshed(snapshot)", self.manager)

    def test_f03_switch_rebuilds_rows_and_prunes_removed_tools(self):
        self.assertIn("helpRowEpoch &+= 1", self.manager)
        id_lines = [line for line in self.manager.splitlines()
                    if ".id(" in line and "t.name" in line]
        self.assertTrue(any("upstreamName" in line and "helpRowEpoch" in line
                            for line in id_lines),
                        "工具行 id 必须含 upstreamName 与 helpRowEpoch 以触发重新登记")
        self.assertIn("helpFrames.retain(Set(names))", self.manager)
        self.assertIn("func retain(_ names: Set<String>)", self.help)


if __name__ == "__main__":
    unittest.main()
