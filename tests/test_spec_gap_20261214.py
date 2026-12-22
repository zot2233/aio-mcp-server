import os
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MANAGER = os.path.join(ROOT, "gui", "AIOMCPManager.swift")
HELP_HOVER = os.path.join(ROOT, "gui", "HelpHover.swift")


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def code_lines(text):
    """去掉行尾注释后的源码行：注释里提到旧写法不应被当成代码命中。"""
    out = []
    for line in text.split("\n"):
        stripped = line.lstrip()
        if stripped.startswith("//"):
            continue
        out.append(line)
    return "\n".join(out)


class SpecGapRegressionTests(unittest.TestCase):
    """2026-12-14 只读核对指出的四处缺口，逐条钉住，防止回退。

    这里只锁「结构必须存在 / 必须不存在」；语义正确性由
    tests/test_help_hover.swift 与 tests/test_main_window_visibility.swift 的行为断言负责。
    """

    @classmethod
    def setUpClass(cls):
        cls.raw = read(MANAGER)
        cls.src = code_lines(cls.raw)
        cls.help = read(HELP_HOVER)

    def has(self, needle):
        return needle in self.src

    def test_ac2_onappear_does_not_gate_timers_behind_bootstrap(self):
        self.assertFalse(self.has("guard !didBootstrap else { return }"),
                         "onAppear 不得再用 guard 把定时器挡在首帧之外")
        appear = self.src[self.src.index(".onAppear {"):]
        appear = appear[:appear.index(".onDisappear")]
        self.assertTrue("if !didBootstrap {" in appear, "首帧初始化应改为 if 块")
        self.assertTrue("startTimers()" in appear, "每次出现都必须启定时器")
        self.assertTrue("installScrollMonitor()" in appear, "每次出现都必须装滚动监听")
        boot = appear.index("if !didBootstrap {")
        self.assertGreater(appear.index("startTimers()"), boot,
                           "startTimers 必须落在首帧判断之外")
        self.assertGreater(appear.index("installScrollMonitor()"), boot,
                           "installScrollMonitor 必须落在首帧判断之外")

    def test_ac2_stop_and_start_are_idempotent_safe(self):
        body = self.src.split("private func startTimers()")[1][:300]
        self.assertTrue("stopTimers()" in body, "startTimers 必须先停旧定时器（幂等）")
        self.assertTrue(self.has("guard scrollMonitor == nil else"),
                        "installScrollMonitor 必须有 nil 判据（幂等）")

    def test_ac6_batch_task_stops_on_cancellation(self):
        self.assertFalse(self.has("try? await Task.sleep(nanoseconds: 100_000_000)"),
                         "分批任务的取消错误不得被 try? 吞掉")
        block = self.src[self.src.index('.task(id: "')::]
        block = block[:block.index('.padding(.vertical, 20)')]
        for needle in ("do {", "} catch {", "Task.isCancelled"):
            self.assertTrue(needle in block, "取消路径缺少：" + needle)

    def test_ac6_help_cache_is_invalidated_per_upstream(self):
        block = self.src[self.src.index(".onChange(of: upstreamName) {"):]
        block = block[:block.index(".onChange(of: upstreamMode)")]
        self.assertTrue("helpFrames.reset()" in block, "切换上游必须作废帮助帧")
        self.assertTrue("helpHover.clear()" in block, "切换上游必须清掉气泡")
        self.assertTrue("func reset()" in self.help, "帧盒必须提供 reset")
        self.assertTrue("generation &+= 1" in self.help, "reset 必须推进代次")

    def test_ac6_limit_text_updates_without_geometry_change(self):
        self.assertFalse(self.has("helpFrames.texts[t.name] ="),
                         "文案不得再写在几何回调里")
        self.assertTrue(self.has("helpFrames.setFrame(f, for: t.name)"), "几何只登记位置")
        self.assertTrue(self.has("limitHelpText(configuredLimit: configuredLimit, limit: limit)"),
                        "文案必须由 limit/配置驱动刷新")
        self.assertTrue(self.has("helpFrames.setText(text, for: t.name)"), "文案单独写入")

    def test_ac6_switch_help_is_restored(self):
        self.assertTrue(self.has('.help(T("tools.switch_help"))'), "开关必须恢复 products 文案")

    def test_ac7_hover_state_is_not_card_state(self):
        self.assertFalse(self.has("@State private var hoverPoint"), "hoverPoint 不得是整卡状态")
        self.assertFalse(self.has("@State private var hoverHelp"), "hoverHelp 不得是整卡状态")
        self.assertTrue(self.has("@State private var helpHover = HelpHoverRelay()"),
                        "悬停必须走通道")
        self.assertTrue(self.has("private struct HelpBubbleLayer: View {"), "必须有独立气泡层")
        self.assertTrue(self.has("box.isValid(snapshot)"), "渲染前必须做失效探针复核")

    def test_ac7_relay_is_not_observable_object(self):
        self.assertFalse("class HelpHoverRelay: ObservableObject" in self.help,
                         "ObservableObject 会让持有者跟着失效，隔离即失效")
        self.assertTrue("PassthroughSubject<HoverSnapshot, Never>" in self.help,
                        "通道必须是 PassthroughSubject")

    def test_ac4_main_window_visibility_is_testable(self):
        self.assertTrue(os.path.exists(os.path.join(ROOT, "gui", "MainWindowVisibility.swift")))
        self.assertTrue(os.path.exists(os.path.join(ROOT, "tests",
                                                    "test_main_window_visibility.swift")))
        app = read(os.path.join(ROOT, "gui", "AIOMCPManagerApp.swift"))
        self.assertFalse("enum MainWindowVisibility {" in app,
                         "该类型不得再内联在含 @main 的文件里")

    def test_build_script_compiles_new_sources(self):
        build = read(os.path.join(ROOT, "build_gui.sh"))
        for name in ("RuntimeDiag.swift", "MainWindowVisibility.swift", "HelpHover.swift"):
            self.assertTrue(name in build, "构建脚本缺少：" + name)


if __name__ == "__main__":
    unittest.main()
