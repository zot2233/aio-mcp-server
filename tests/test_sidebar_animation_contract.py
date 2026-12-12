#!/usr/bin/env python3
"""Regression contract: sidebar is fixed visible, no collapse toggle.

2026-12-05: 收起侧栏功能移除——侧栏固定展开，系统 sidebar toggle 在窗口层隐藏。
2026-12-06: 返回/主页移到侧栏顶部，详情列不再用全局 toolbar 占位。
"""
import fnmatch
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
SWIFT = ROOT / "gui" / "AIOMCPManager.swift"
CATALOG_SWIFT = ROOT / "gui" / "ClientCatalog.swift"
ICON_STYLE_SWIFT = ROOT / "gui" / "IDEIconStyle.swift"
RESOURCES = ROOT / "gui" / "Resources"
BUILD_SCRIPT = ROOT / "build_gui.sh"


def swift_calls(text, callee):
    """Yield (call match, balanced argument source) without locking line layout."""
    for match in re.finditer(rf"\b{re.escape(callee)}\s*\(", text):
        start = match.end()
        depth = 1
        index = start
        in_string = False
        while index < len(text) and depth:
            char = text[index]
            if char == '"' and (index == start or text[index - 1] != "\\"):
                in_string = not in_string
            elif not in_string:
                if char == "(":
                    depth += 1
                elif char == ")":
                    depth -= 1
            index += 1
        if depth:
            raise AssertionError(f"unclosed Swift call: {callee}")
        yield match, text[start:index - 1]


def swift_argument(arguments, label):
    match = re.search(rf"\b{re.escape(label)}\s*:\s*(nil|\"(?:[^\"\\]|\\.)*\")", arguments)
    if not match:
        raise AssertionError(f"missing Swift argument {label}: {arguments}")
    value = match.group(1)
    return None if value == "nil" else value[1:-1]


class SidebarContractTests(unittest.TestCase):
    def setUp(self):
        self.text = SWIFT.read_text(encoding="utf-8")

    def icon_descriptors(self):
        source = ICON_STYLE_SWIFT.read_text(encoding="utf-8")
        descriptors = {}
        unknown = None
        for match, arguments in swift_calls(source, "Descriptor"):
            descriptor = (
                swift_argument(arguments, "light"),
                swift_argument(arguments, "dark"),
                swift_argument(arguments, "symbol"),
            )
            key_match = re.search(r'"([^"]+)"\s*:\s*$', source[:match.start()])
            if key_match:
                key = key_match.group(1)
                self.assertNotIn(key, descriptors, f"duplicate icon descriptor for {key}")
                descriptors[key] = descriptor
            elif "unknownDescriptor" in source[max(0, match.start() - 100):match.start()]:
                unknown = descriptor
        self.assertIsNotNone(unknown, "unknownDescriptor must be declared")
        return source, descriptors, unknown

    def catalog_keys(self):
        source = CATALOG_SWIFT.read_text(encoding="utf-8")
        initializers = re.findall(
            r"(?:\.init|ClientCatalogEntry)\(\s*key\s*:\s*\"([^\"]+)\"", source)
        self.assertGreater(len(initializers), 20, "catalog key extraction found too few entries")
        self.assertEqual(len(initializers), len(set(initializers)),
                         "ClientCatalog keys must be unique")
        return set(initializers)

    def assertBuildCopies(self, resource_name, build):
        filename = f"{resource_name}.png"
        explicit = re.findall(r"^\s*cp\s+(?:\S*/)*([^\s/]+\.png)\s+", build, re.MULTILINE)
        globs = re.findall(r"for\s+\w+\s+in\s+gui/Resources/([^\s;]+\.png)\s*;", build)
        self.assertTrue(
            filename in explicit or any(fnmatch.fnmatch(filename, pattern) for pattern in globs),
            f"build_gui.sh does not copy declared resource {filename}")

    def test_sidebar_is_always_visible(self):
        self.assertIn("NavigationSplitView(columnVisibility: .constant(.all))", self.text)
        self.assertNotIn("private var sidebarVisibility", self.text)

    def test_sidebar_toggle_is_removed(self):
        # 2026-12-06：改用纯 SwiftUI 的 toolbar(removing:) 去掉系统侧栏开关。
        self.assertIn(".toolbar(removing: .sidebarToggle)", self.text)
        self.assertNotIn("SidebarToggleRemover", self.text)
        self.assertNotIn("com.apple.SwiftUI.navigationSplitView.toggleSidebar", self.text)
        self.assertNotIn("aio.toolbar.sidebar", self.text)

    def test_sidebar_toggle_cannot_come_back(self):
        # 2026-12-11 用户令：系统侧栏开关钮（Hide Sidebar）不许再出现。
        # SwiftUI 会在窗口重新成为 key 时重插 item，所以隐藏整条 toolbar + 按标识摘除 + 事件兜底。
        app = (ROOT / "gui" / "AIOMCPManagerApp.swift").read_text(encoding="utf-8")
        self.assertIn("w.toolbar?.isVisible = false", app)
        self.assertIn("item.itemIdentifier.rawValue.lowercased().contains(\"togglesidebar\")", app)
        self.assertIn("NSWindow.didBecomeKeyNotification", app)
        self.assertIn("toolbar.isVisible = false", app)

    def test_window_is_fixed_size_without_fullscreen_or_zoom(self):
        # 2026-12-11 用户令：去掉全屏模式、不准缩放，窗口固定 1100×820。
        app = (ROOT / "gui" / "AIOMCPManagerApp.swift").read_text(encoding="utf-8")
        self.assertIn("w.styleMask.remove(.resizable)", app)
        self.assertIn("w.collectionBehavior.remove(.fullScreenPrimary)", app)
        self.assertIn("w.collectionBehavior.insert(.fullScreenNone)", app)
        # 2026-12-12 用户令：三颗灯要齐，绿钮不再隐藏（窗口不可缩放，它是系统画出的禁用态）。
        self.assertIn("w.standardWindowButton(.zoomButton)?.isHidden = false", app)
        # 双击标题栏「铺满/收回」不再挂监听（实现留着，纯几何用例仍在测）。
        self.assertIn("// installDoubleClickMonitor()", self.text)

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
        # 2026-12-12 用户令：窗口改回非不透明 + 清空底色，侧栏才能取到系统侧栏材质；
        # 详情列自行铺不透明底。
        self.assertIn("w.isOpaque = false", app)
        self.assertIn("w.backgroundColor = .clear", app)

    def test_limit_picker_is_compact_and_uniform(self):
        self.assertIn(".frame(width: 92)", self.text)
        self.assertNotIn(".frame(width: 112)", self.text)
        self.assertIn('.font(.system(size: 12, weight: .medium, design: .monospaced))', self.text)

    def test_tool_description_has_no_arrow_placeholder(self):
        self.assertIn("// 描述固定在第二行并占满整行", self.text)
        self.assertNotIn("Image(systemName: expandedToolDescriptions.contains(t.name)", self.text)

    def test_unidentified_clients_use_app_intent_icon(self):
        source, _, unknown = self.icon_descriptors()
        light, dark, symbol = unknown
        self.assertEqual(light, "appintent")
        self.assertEqual(dark, "appintent-dark")
        self.assertEqual(symbol, "questionmark.app.dashed")
        self.assertRegex(
            source,
            r'if\s+key\s*==\s*"unknown"\s*\|\|\s*key\.hasPrefix\("x-"\)\s*\{\s*'
            r'return\s+unknownDescriptor\s*\}')
        self.assertRegex(
            source,
            r'return\s+descriptors\[key\]\s*\?\?\s*unknownDescriptor')
        self.assertIn("IDEIconStyle.descriptor(for: key)", self.text)
        self.assertNotIn('Image(systemName: "questionmark.app.dashed")', self.text)
        build = BUILD_SCRIPT.read_text(encoding="utf-8")
        for resource_name in (light, dark):
            resource = RESOURCES / f"{resource_name}.png"
            self.assertTrue(resource.is_file(), f"missing {resource.name}")
            self.assertBuildCopies(resource_name, build)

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
        # 2026-12-12 用户令：列头去掉「标题 + 冒号」，只留标题，与数据行同宽同向。
        self.assertNotIn('T("col.result") + T("label_colon")', self.text)
        self.assertNotIn('T("col.time") + T("label_colon")', self.text)
        self.assertIn('Text(T("col.result"))', self.text)
        self.assertIn('Text(T("col.time"))', self.text)
        # 表头与数据行必须同向：结果/时间/耗时右对齐，工具/下游/上游左对齐。
        self.assertEqual(self.text.count(".frame(width: cols.result, alignment: .trailing)"), 1)
        self.assertEqual(self.text.count(".frame(width: cols.time, alignment: .trailing)"), 1)
        # 结果列两个调用点（超时行的「取回」按钮 + 普通状态文字）都必须右对齐，
        # 否则同一列只有超时行会左漂（2026-12-12 实测过的缺陷）。
        self.assertEqual(self.text.count(".frame(width: columns.result, alignment: .trailing)"), 2)
        self.assertNotIn(".frame(width: columns.result, alignment: .leading)", self.text)
        self.assertEqual(self.text.count(".frame(width: columns.time, alignment: .trailing)"), 1)
        self.assertIn(".frame(width: columns.client, alignment: .leading)", self.text)
        # 表头与数据行共用同一把尺子：都钉在 track（六列 + 五道列距）上。
        # 2026-12-12 实测：原来表头用 maxWidth:.infinity、数据行用列宽之和，
        # 六次 floor 的零头全丢在行尾，行 777 / 表头 780，选中底色右缘对不上。
        start = self.text.index("// 表头与数据行共用同一组比例列。")
        end = self.text.index("Divider().opacity(0.25)", start)
        self.assertIn(".frame(width: cols.track, alignment: .leading)", self.text[start:end])
        self.assertIn(".frame(width: columns.track, alignment: .leading)", self.text)
        self.assertIn("var track: CGFloat", self.text)
        self.assertIn("widths.append(max(0, available - widths.reduce(0, +)))", self.text)
        # 结果列不逐项缩放：同列字号必须一致，超宽一律截断。
        row_start = self.text.index("private func callRow(")
        row_end = self.text.index("Text(clockText(", row_start)
        self.assertNotIn("minimumScaleFactor", self.text[row_start:row_end])

    def test_ide_icon_keys_are_registered_and_bundled(self):
        source, descriptors, unknown = self.icon_descriptors()
        catalog_keys = self.catalog_keys()
        missing_descriptors = sorted(catalog_keys - descriptors.keys())
        self.assertEqual(missing_descriptors, [],
                         "every ClientCatalog key needs an explicit IDEIconStyle descriptor")
        self.assertEqual(len(descriptors), len(catalog_keys),
                         "descriptor table and ClientCatalog should not drift")

        build = BUILD_SCRIPT.read_text(encoding="utf-8")
        # 通配符复制：新增 ide-*.png 不再需要手工维护清单。
        self.assertIn("for f in gui/Resources/ide-*.png; do", build)
        self.assertIn('for f in gui/Resources/*-dark.png; do', build)

        for key in sorted(catalog_keys):
            light, dark, symbol = descriptors[key]
            self.assertTrue(symbol, f"{key} needs an SF Symbol fallback")
            self.assertEqual(light is None, dark is None,
                             f"{key} light/dark resources must be paired")
            for resource_name in (light, dark):
                if resource_name is None:
                    continue
                resource = RESOURCES / f"{resource_name}.png"
                self.assertTrue(resource.is_file(),
                                f"{key} references missing {resource.name}")
                self.assertBuildCopies(resource_name, build)
                self.assertNotIn("intl", resource_name,
                                 f"{key} must not bind the qoder international artwork")

        # 保留原 11 个品牌的原图与裁边素材检查；深色原图/裁边图也必须成套。
        branded_keys = ("trae", "workbuddy", "kimi", "qodercn", "qoder",
                        "minimax", "zcode", "t3code", "doubao", "qwen", "xcode")
        for key in branded_keys:
            for suffix in ("", "-trim", "-dark", "-dark-trim"):
                filename = f"ide-{key}{suffix}.png"
                self.assertTrue((RESOURCES / filename).is_file(), f"missing {filename}")

        qoder = descriptors["qoder"]
        qodercn = descriptors["qodercn"]
        self.assertEqual(qoder[:2], ("ide-qoder-trim", "ide-qoder-dark-trim"))
        self.assertEqual(qodercn[:2], ("ide-qodercn-trim", "ide-qodercn-dark-trim"))
        self.assertNotEqual(qoder[:2], qodercn[:2])
        self.assertEqual(descriptors["qwen"][:2],
                         ("ide-qwen-trim", "ide-qwen-dark-trim"))
        self.assertEqual(descriptors["xcode"][:2],
                         ("ide-xcode-trim", "ide-xcode-dark-trim"))
        self.assertEqual(descriptors["trae"][1], "ide-trae-dark-trim")

        # 国际版没有独立 catalog key：四张素材继续保留，但不能进入描述表或预加载。
        for filename in ("ide-qoder-intl.png", "ide-qoder-intl-trim.png",
                         "ide-qoder-intl-dark.png", "ide-qoder-intl-dark-trim.png"):
            self.assertTrue((RESOURCES / filename).is_file(),
                            f"international artwork must be retained: {filename}")
        all_declared_names = [name for descriptor in descriptors.values()
                              for name in descriptor[:2] if name]
        all_declared_names.extend(name for name in unknown[:2] if name)
        self.assertFalse(any("intl" in name for name in all_declared_names))
        preload = re.search(
            r"static\s+let\s+allResourceNames[\s\S]*?return\s+names", source)
        self.assertIsNotNone(preload, "IDEIconStyle.allResourceNames must build its list")
        self.assertNotIn("intl", preload.group(0))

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
        # 2026-12-10：右键菜单只留「退出」，打开主窗口唯一路径是左键点击菜单栏图标。
        # 旧断言要求菜单里含「打开 AIO MCP」，与现行产品口径相反，已作废。
        self.assertNotIn('NSMenuItem(title: "打开 AIO MCP"', app)
        self.assertIn('NSMenuItem(title: "退出 AIO MCP"', app)
        self.assertIn("view.onClick", app)
        self.assertIn("var monochrome: Bool = false", self.text)

    def test_oauth_waiting_and_activation_refresh_exist(self):
        self.assertIn("@State private var awaitingOAuth = false", self.text)
        self.assertIn("NSWorkspace.shared.open(url)", self.text)
        self.assertIn("oauth?.state", self.text)
        self.assertIn("NSApplication.didBecomeActiveNotification", self.text)
        # 只锁语义、不锁缩进：这段在 onReceive 里嵌套层级会随布局调整变化。
        self.assertRegex(
            self.text,
            r"if awaitingOAuth \{\s*awaitingOAuth = false\s*onChanged\(\)\s*\}")


if __name__ == "__main__":
    unittest.main()
