# -*- coding: utf-8 -*-
"""详情页标题布局与改名落库的契约用例（对 Swift 源码做静态断言）。"""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = (ROOT / "gui/AIOMCPManager.swift").read_text(encoding="utf-8")


class DetailHeaderLayoutContractTest(unittest.TestCase):
    def _header_block(self):
        # 详情页的 header：必须锚在 UpstreamDetail 里，
        # 否则会匹配到首页 HomeDashboard 同名的 header。
        s = SRC.find("struct UpstreamDetail: View {")
        self.assertGreater(s, 0, "找不到 UpstreamDetail")
        i = SRC.find("private var header: some View {", s)
        self.assertGreater(i, 0, "找不到详情页 header")
        j = SRC.find("private func cancelNameEdit()", i)
        self.assertGreater(j, i, "找不到详情页 header 结尾")
        return SRC[i:j]

    def test_state_and_oauth_tags_sit_at_trailing_side_before_switch(self):
        block = self._header_block()
        title = block.find("Text(displayName)")
        policy = block.find("policyInline", title)
        state = block.find("Text(state.label)", title)
        toggle = block.find('Toggle(T("enable")', title)
        self.assertTrue(all(i >= 0 for i in (title, policy, state, toggle)))
        # 2026-12-12 用户令：排队策略并入标题卡第二行（第一行放不进：实测开关会溢出）。
        # 第一行仍是 标题 → 状态 → 授权 → 开关，控件行在其后。
        # 2026-12-12 用户令：控件并入标题**同一行**，夹在标题与状态胶囊之间。
        self.assertLess(title, policy)
        self.assertLess(policy, state)
        # 2026-12-12 用户令：授权标签整块移除，状态只留一颗灯。
        self.assertNotIn("if let oauth", block)
        self.assertIn("Circle()", block)
        self.assertLess(state, toggle)
        self.assertNotIn("VStack(alignment: .leading, spacing: 8)", block)
        # 四个控件确实存在且带原判定（读写路径不变）。
        # 模式滑块已按用户令移除（直通/串行/限流由 agent 侧决定），只剩三个数字控件。
        for ident in ("concurrency", "timeout", "priority"):
            self.assertIn(f"aio.detail.\\(up.name).{ident}", SRC)
        # 独立的排队策略卡已删除（标题文案不再被使用）。
        self.assertNotIn('Text(T("policy.title"))', SRC)

    def test_policy_fields_share_one_frame(self):
        """三个数字控件必须共用同一外框常量；禁各自写死宽度（曾出现 88/96/88）。"""
        src = (ROOT / "gui" / "AIOMCPManager.swift").read_text(encoding="utf-8")
        self.assertIn("private let policyFieldWidth: CGFloat = 132", src)
        self.assertEqual(src.count("fixedWidth: policyFieldWidth"), 3)
        for leftover in ("fixedWidth: 100", "fixedWidth: 96", "fixedWidth: 88"):
            self.assertNotIn(leftover, src)
        # 2026-12-12 用户令：只有超时带单位 s；并发/优先级不再带自造单位。
        self.assertIn('unit: "s"', src)
        for gone in ('unit: "个"', 'unit: "级"'):
            self.assertNotIn(gone, src)
        # 控件高度按 28pt 口径（用户优先要求），不是 46。
        self.assertIn(".frame(width: fixedWidth, height: 28)", src)
        # 外框只由 fixedWidth 决定。
        self.assertNotIn(".frame(width: fixedWidth, height: 46)", src)

    def test_segmented_hit_test_uses_real_geometry_and_no_double_animation(self):
        """分段拖动命中必须扣掉内距与段间距；拖动期间不得叠第二层动画。"""
        src = (ROOT / "gui" / "AIOMCPManager.swift").read_text(encoding="utf-8")
        start = src.index("private struct GlassSegmented")
        end = src.index("private struct GlassNumberField", start)
        body = src[start:end]
        # 段宽 = (轨道宽 - 2×内距 - (段数-1)×间距) / 段数
        self.assertIn("let inner = max(1, trackWidth - inset * 2 - gap * (count - 1))", body)
        self.assertIn("Int((x + gap / 2) / (segW + gap))", body)
        self.assertNotIn("Int(value.location.x / segW)", body)
        # 拖动期间关动画（body 上已有一条 .animation(value: selection)）
        self.assertIn("t.disablesAnimations = true", body)
        self.assertNotIn("withAnimation(Motion.smooth(0.14)) { selection = tags[idx] }", body)

    def test_title_has_max_width(self):
        self.assertIn("private let detailTitleMaxWidth: CGFloat = 320", SRC)
        self.assertIn("maxWidth: detailTitleMaxWidth", self._header_block())

    def test_long_title_is_single_line_truncated(self):
        block = self._header_block()
        self.assertIn(".lineLimit(1)", block)
        self.assertIn(".truncationMode(.tail)", block)

    def test_rename_compares_against_server_truth(self):
        # 回归：输入时 displayNameOverride 已跟着变成新值，拿它比较会永远相等，
        # 服务端调用被直接跳过（改名不落库）。必须与服务端真值比。
        i = SRC.find("private func commitName()")
        self.assertGreater(i, 0)
        block = SRC[i:i + 1200]
        self.assertIn("guard value != up.displayLabel else {", block)
        self.assertNotIn("guard value != displayName else {", block)

    def test_detail_width_is_pinned_to_outer_geometry(self):
        # 回归（2026-12-11 用户报障）：点标题改名、回车提交时，详情里的文本框一聚焦，
        # ScrollView 会把内容按「整个窗口宽度」重测一次（实测 812 → 1100），右侧状态胶囊
        # 和启用开关被推到窗口外再弹回，整页向右抽搐。详情内容宽度必须用外层（稳定的）
        # 详情区几何钉死，内部再怎么测都不能撑宽。
        i = SRC.find("UpstreamDetail(client: client, up: up")
        self.assertGreater(i, 0, "找不到 UpstreamDetail 调用")
        block = SRC[i:i + 1600]
        self.assertIn(".frame(width: max(0, geo.size.width - 24), alignment: .leading)", block)


if __name__ == "__main__":
    unittest.main()
