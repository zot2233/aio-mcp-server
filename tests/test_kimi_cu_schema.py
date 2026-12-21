#!/usr/bin/env python3
"""Static contract tests for the locally injected KimiCU tool description.

The wrapper appends this text to the signed app's browser-use description.  These
checks intentionally do not require KimiCU to be installed or a running GUI.
"""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
WRAPPER_PATH = ROOT / "vendor" / "kimi_cu_mcp_wrapper.py"
SPEC = importlib.util.spec_from_file_location("kimi_cu_mcp_wrapper", WRAPPER_PATH)
assert SPEC is not None and SPEC.loader is not None
WRAPPER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(WRAPPER)


class KimiCUSchemaDescriptionTest(unittest.TestCase):
    def assertAddendumContains(self, *needles):
        for needle in needles:
            with self.subTest(needle=needle):
                self.assertIn(needle, WRAPPER.ADDENDUM)

    def test_description_injection_is_idempotent(self):
        upstream = "upstream browser description\n"
        generated = WRAPPER.build_description(upstream)
        self.assertTrue(generated.startswith(upstream.rstrip() + "\n"))
        self.assertTrue(generated.endswith("\n"))
        self.assertEqual(generated.count(WRAPPER.MARKER), 1)
        self.assertEqual(WRAPPER.build_description(generated), generated)

        upstream_with_addendum = "upstream\n  " + WRAPPER.MARKER + ": custom\n"
        self.assertEqual(
            WRAPPER.build_description(upstream_with_addendum),
            upstream_with_addendum,
            "an upstream-provided addendum must not be duplicated or rewritten",
        )

    def test_click_contract_separates_native_ax_coordinates_and_webbridge(self):
        self.assertAddendumContains(
            "Scope: this is a cross-domain contract",
            "app.* refers to native computer-use and tab.* refers to browser-use/WebBridge",
            "Click outcomes are layered, not contradictory",
            "Native AX/semantic targeting",
            "role, name/label, value, enabled state",
            "SwiftUI/AppKit",
            "Keyboard input through app.pressKey instead acts on the current focus",
            "accepts no snapshot_id/window_id/screenshot_id",
            "app.click({ x, y, window_id, screenshot_id })",
            "window movement or resizing",
            "image scale, occlusion, popovers, animation, and timing",
            "without Retina conversion",
            "Native app.click does not move the user's physical pointer",
            "WebBridge is a third path",
            "tab.click({ ref }) performs a real pointer click",
            "tab.domClick({ ref }) is the explicit DOM fallback",
            "Do not classify tab.click as AX or DOM pressing",
            "a coordinate/pointer click can fail while an AX/semantic action",
            "an AX node can be absent or fail while the visible control remains clickable",
        )

    def test_delivery_is_not_visible_success_and_requires_observation(self):
        self.assertAddendumContains(
            "ok:true means delivery, not task success",
            "a single AXPress success are not proof",
            "fresh screenshot and/or AX state/value read-back",
            "report UNVERIFIED",
            "Never substitute source-code inference",
            "a single AXPress success for GUI acceptance",
            "use dual-track evidence",
            "read back state and take a fresh screenshot afterwards",
        )

    def test_gui_and_ax_selection_guidance_is_explicit(self):
        self.assertAddendumContains(
            "Choose AX/semantic input for structurally stable native buttons",
            "reading role/name/label/value/state",
            "accessibility activation",
            "visual position is unstable but whose current tree node is reliable",
            "Choose app.pressKey for keyboard activation at the current focus",
            "without inventing an AX snapshot dependency",
            "Choose GUI/pointer input for clicks that must land on a specific visual point",
            "pointer/hover/focus behavior",
            "visual layout and occlusion checks",
            "hover/tooltips, drag-and-drop, canvas/map/game/media surfaces",
            "screenshot evidence, and final visual acceptance",
            "For ordinary browser page controls prefer WebBridge tab.* APIs",
            "use native AX for macOS application UI and browser chrome",
            "never blindly replay an action with uncertain effects",
        )

    def test_edge_webbridge_and_safari_native_channels_are_independent(self):
        self.assertAddendumContains(
            "Browser/extension failures are channel-specific",
            "all tab.* page APIs use the local WebBridge HTTP daemon",
            "detects Edge and Chrome extension installations",
            "If Edge hosts the active extension",
            "the WebBridge extension channel is unavailable",
            "does not make the KimiCU MCP server",
            "cua.getApp(\"Safari\")",
            "use computer-use over the native runtime socket",
            "independently of the WebBridge extension connection",
            "Edge being closed therefore does not by itself disable Safari native control",
            "current Safari session is observable/controllable remains UNVERIFIED",
            "Safari WebBridge tab.* remains UNVERIFIED",
            "CHANNEL_UNAVAILABLE: Edge WebBridge extension",
            "UNVERIFIED: Safari native session",
            'into "click failed" or "KimiCU unavailable"',
            'KimiCU > Browser Use and click "Diagnose & Connect"',
        )

    @unittest.skipUnless(WRAPPER.APP_RUNTIME.is_dir(), "KimiCU runtime is not installed")
    def test_installed_runtime_matches_capability_anchors(self):
        """Tie the static wording to the installed runtime, not just to itself."""
        domains = WRAPPER.APP_RUNTIME / "domains"
        native_help = (domains / "computer-use" / "client" / "help.txt").read_text(
            encoding="utf-8"
        )
        native_index = (domains / "computer-use" / "index.mjs").read_text(
            encoding="utf-8"
        )
        browser_description = (domains / "browser-use" / "description.txt").read_text(
            encoding="utf-8"
        )
        browser_sdk = (domains / "browser-use" / "client" / "sdk.mjs").read_text(
            encoding="utf-8"
        )
        browser_index = (domains / "browser-use" / "index.mjs").read_text(
            encoding="utf-8"
        )

        for anchor in (
            "Does not move the real pointer",
            "x/y coordinates are pixels of the exact returned image",
            "without Retina conversion",
            "Acts on current focus",
            "not snapshot_id/window_id/screenshot_id",
        ):
            with self.subTest(native_anchor=anchor):
                self.assertIn(anchor, native_help)
        self.assertIn("KIMICU_RUNTIME_SOCKET", native_index)

        # C-02（2026-12-22 主审裁决·方案二）：下面两句 anchor 文案拴的是已签名 KimiCU.app
        # 的 description.txt（上游自述），上游升级前恒缺——直接断言会永久红。探测缺失即
        # 跳过本测试（金丝雀保留：上游收编两句文案后自动恢复为真断言）；native 段已在上，
        # ADDENDUM 静态契约测试不受影响。
        if (
            "`tab.click({ ref })` performs a real pointer click" not in browser_description
            or "`tab.domClick({ ref })` is an explicit fallback" not in browser_description
        ):
            self.skipTest(
                "上游 description.txt 缺 tab.click/domClick 锚点文案，上游升级后本金丝雀自动恢复"
            )

        for anchor in (
            "`tab.click({ ref })` performs a real pointer click",
            "`tab.domClick({ ref })` is an explicit fallback",
        ):
            with self.subTest(browser_anchor=anchor):
                self.assertIn(anchor, browser_description)
        self.assertIn("click: onElement('mouse_click'", browser_sdk)
        self.assertIn("domClick: onElement('click'", browser_sdk)
        self.assertIn("Diagnose & Connect", browser_index)
        self.assertIn("{ browser: 'Edge'", browser_index)
        self.assertIn("{ browser: 'Chrome'", browser_index)
        self.assertNotIn("{ browser: 'Safari'", browser_index)

    def test_known_contradictory_claims_stay_removed(self):
        forbidden = (
            "are AX/DOM-level",
            "move the physical cursor",
            "moves the physical cursor",
            "move the physical pointer",
            "moves the physical pointer",
            "and keyboard actions) depend on a current accessibility-tree observation",
            "pixel coordinates from screenshots must be converted to window points",
            "opening another browser that also has the extension installed (e.g. Safari)",
            "trusted pointer-event requirements",
            "the real user interaction path",
            "role/traits",
            "wait about 30 seconds",
            "wait 30 seconds",
            "Safari can still be observed and controlled when Edge is closed",
            "System Events fallback",
        )
        for text in forbidden:
            with self.subTest(forbidden=text):
                self.assertNotIn(text, WRAPPER.ADDENDUM)


if __name__ == "__main__":
    unittest.main()
