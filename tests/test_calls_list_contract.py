#!/usr/bin/env python3
"""回归契约：最近工具调用的列宽、冻结快照与时间窗（2026-12-12）。

- 列宽最后一位吃零头：六列之和恒等于可用宽度，表头 / 数据行 / 选中底色右缘同线。
- 冻结快照只在滚离顶部 >24pt 且数据非空时建立：启动瞬间的几何抖动不再把列表冻成空，
  也不会把「只加载了一段的旧快照」锁死后不再加行。
- 时间窗补「近 2 小时」档（对齐 2 小时读取缓存），缓存内的更早记录可以继续下滚看到。
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SWIFT = (ROOT / "gui" / "AIOMCPManager.swift").read_text(encoding="utf-8")
L10N = (ROOT / "gui" / "L10n.swift").read_text(encoding="utf-8")


class ColumnTrackContract(unittest.TestCase):
    def test_last_column_absorbs_rounding(self):
        self.assertRegex(SWIFT, r"widths\.append\(max\(0,\s*available - widths\.reduce\(0, \+\)\)\)")
        self.assertRegex(SWIFT, r"var track: CGFloat \{")

    def test_header_and_row_pin_to_same_track(self):
        self.assertIn(".frame(width: cols.track, alignment: .leading)", SWIFT)
        self.assertIn(".frame(width: columns.track, alignment: .leading)", SWIFT)

    def test_track_recomputed_from_geometry_not_window(self):
        # 行宽必须以卡片几何宽度重算，不能读窗口宽度（否则分屏/裁切后会越界）。
        self.assertIn("let cols = callColumns(geo.size.width)", SWIFT)


class RowGeometryContract(unittest.TestCase):
    """2026-12-13 审查 F-C11/F-C15：行高必须是事实，AX 翻页的 /26 才成立。"""

    def test_row_height_is_pinned_26(self):
        self.assertIn(".frame(height: 26)", SWIFT)

    def test_ax_paging_uses_pinned_row_height(self):
        self.assertIn("Int(geo.size.height / 26)", SWIFT)
        self.assertIn("Int((callsOffset / 26).rounded())", SWIFT)


class FreezeContract(unittest.TestCase):
    def test_three_zone_threshold(self):
        self.assertRegex(SWIFT, r"geo\.visibleRect\.minY <= 8 \? 0")
        self.assertRegex(SWIFT, r"geo\.visibleRect\.minY < 24 \? 1 : 2")

    def test_freeze_requires_non_empty_snapshot(self):
        self.assertRegex(
            SWIFT,
            r"if zone == 2, oldZone != 2, !calls\.isEmpty \{\s*frozenCalls = calls",
        )

    def test_returning_to_top_always_unfreezes(self):
        self.assertRegex(SWIFT, r"\} else if zone == 0 \{\s*frozenCalls = nil")


class TimeWindowContract(unittest.TestCase):
    def test_two_hour_option_present(self):
        self.assertIn("ForEach([300, 1800, 3600, 7200]", SWIFT)
        self.assertIn("filter.hours", SWIFT)

    def test_hours_key_localized_both_languages(self):
        self.assertIn('"filter.hours": "近 %d 小时"', L10N)
        self.assertIn('"filter.hours": "Last %d h"', L10N)


if __name__ == "__main__":
    unittest.main()
