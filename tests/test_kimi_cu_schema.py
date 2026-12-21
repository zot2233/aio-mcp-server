#!/usr/bin/env python3
"""Static contract tests for the locally injected KimiCU tool description.

The wrapper appends this text to the signed app's browser-use description.  These
checks intentionally do not require KimiCU to be installed or a running GUI.
"""
import importlib.util
from pathlib import Path
import plistlib
import re
import unicodedata
import unittest

ROOT = Path(__file__).resolve().parents[1]
WRAPPER_PATH = ROOT / "vendor" / "kimi_cu_mcp_wrapper.py"
SPEC = importlib.util.spec_from_file_location("kimi_cu_mcp_wrapper", WRAPPER_PATH)
assert SPEC is not None and SPEC.loader is not None
WRAPPER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(WRAPPER)

RUNTIME_PLIST = WRAPPER.APP_RUNTIME.parents[1] / "Info.plist"

# Capability signatures, not arbitrary prose: each pattern pins the exact tab.*
# call name and a bounded clause.  Formatting differences are folded away by
# compact_description() so both the repository wording and the wording shipped
# by the installed runtime are accepted.
BROWSER_CLICK_POINTER = re.compile(
    r"tab\.click\(\{ref\}\)"
    r"(?:(?!never|doesnot|donot|cannot|willnot|shouldnot)[^.;]){0,80}?"
    r"(?:performs|performing)arealpointerclick"
)
BROWSER_DOM_FALLBACK = re.compile(
    r"tab\.domClick\(\{ref\}\)[^.;]{0,80}?explicit[^.;]{0,40}?fallback"
)

BROWSER_WORDINGS = {
    # Wording used by the repository anchors (backticks, spaced braces, "an").
    "repository": (
        "`tab.click({ ref })` performs a real pointer click on a visible target; "
        "`tab.domClick({ ref })` is an explicit fallback for hidden targets."
    ),
    # Formatting variant consistent with the 2026-12-20 Mac failure shape
    # (compact braces, full-width punctuation, "the explicit DOM fallback").
    "installed-runtime": (
        "`tab.click({ref})` performs a real pointer click；"
        "`tab.domClick({ref})` is the explicit DOM fallback."
    ),
}


def compact_description(text):
    """Fold formatting-only differences: markdown ticks, full-width punctuation, spacing."""
    folded = unicodedata.normalize("NFKC", text).replace("`", "")
    return "".join(folded.split())


def text_excerpt(text, needle, limit=240):
    """Return the half-sentence around a capability clause, bounded."""
    for line in text.splitlines():
        start = line.find(needle)
        if start >= 0:
            if start > 0 and line[start - 1] == "`":
                start -= 1
            segment = line[start:].strip()
            for separator in ("；", ";"):
                if separator in segment:
                    segment = segment.split(separator, 1)[0].strip()
                    break
            return segment if len(segment) <= limit else segment[:limit] + "..."
    return "<line not found>"


def runtime_version():
    """Best-effort read of the installed KimiCU version, for evidence in messages."""
    try:
        with RUNTIME_PLIST.open("rb") as handle:
            info = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException):
        return "unknown"
    value = info.get("CFBundleShortVersionString")
    return str(value) if value else "unknown"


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
        browser_description_path = domains / "browser-use" / "description.txt"
        browser_description = browser_description_path.read_text(encoding="utf-8")
        browser_sdk = (domains / "browser-use" / "client" / "sdk.mjs").read_text(
            encoding="utf-8"
        )
        browser_index = (domains / "browser-use" / "index.mjs").read_text(
            encoding="utf-8"
        )
        version = runtime_version()
        print(f"\nKimiCU runtime version: {version} ({RUNTIME_PLIST})")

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

        compact_browser_description = compact_description(browser_description)
        with self.subTest(browser_anchor="click"):
            self.assertRegex(
                compact_browser_description,
                BROWSER_CLICK_POINTER,
                f"KimiCU runtime {version}: {browser_description_path} must describe "
                "`tab.click({ ref })` as performing a real pointer click; actual: "
                f"{text_excerpt(browser_description, 'tab.click')!r}",
            )
        with self.subTest(browser_anchor="domClick"):
            self.assertRegex(
                compact_browser_description,
                BROWSER_DOM_FALLBACK,
                f"KimiCU runtime {version}: {browser_description_path} must describe "
                "`tab.domClick({ ref })` as an explicit fallback; actual: "
                f"{text_excerpt(browser_description, 'tab.domClick')!r}",
            )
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


class BrowserCapabilityAnchorTest(unittest.TestCase):
    """Guard the tolerant matcher: known wordings pass, missing capability fails."""

    def assertCapabilityPresent(self, description):
        compact = compact_description(description)
        self.assertRegex(compact, BROWSER_CLICK_POINTER)
        self.assertRegex(compact, BROWSER_DOM_FALLBACK)

    def test_known_wordings_pass(self):
        for label, description in BROWSER_WORDINGS.items():
            with self.subTest(wording=label):
                self.assertCapabilityPresent(description)
        click_variants = {
            "performs": "`tab.click({ ref })` performs a real pointer click.",
            "as-performing": (
                "`tab.click({ ref })` is documented as performing a real pointer click."
            ),
        }
        for label, description in click_variants.items():
            with self.subTest(wording=label):
                self.assertRegex(
                    compact_description(description), BROWSER_CLICK_POINTER
                )

    def test_missing_capability_fails(self):
        click_mutations = {
            "click-loses-pointer-semantics": (
                "`tab.click({ ref })` performs a DOM activation."
            ),
            "click-never-performs": (
                "`tab.click({ ref })` never performs a real pointer click."
            ),
            "click-does-not-perform": (
                "`tab.click({ ref })` does not perform a real pointer click."
            ),
            "click-clicks-only": "`tab.click({ ref })` clicks.",
        }
        for label, description in click_mutations.items():
            with self.subTest(mutation=label):
                self.assertIsNone(
                    BROWSER_CLICK_POINTER.search(compact_description(description)),
                    f"click mutant was wrongly accepted: {label}",
                )
        dom_mutations = {
            "domClick-loses-fallback-semantics": (
                "`tab.domClick({ ref })` moves the mouse pointer."
            ),
            "domClick-clicks-only": "`tab.domClick({ ref })` clicks.",
        }
        for label, description in dom_mutations.items():
            with self.subTest(mutation=label):
                self.assertIsNone(
                    BROWSER_DOM_FALLBACK.search(compact_description(description)),
                    f"domClick mutant was wrongly accepted: {label}",
                )
        both = "`tab.click({ ref })` clicks; `tab.domClick({ ref })` clicks."
        compact = compact_description(both)
        matched = bool(BROWSER_CLICK_POINTER.search(compact)) and bool(
            BROWSER_DOM_FALLBACK.search(compact)
        )
        self.assertFalse(matched, "mutant was wrongly accepted: both-clauses-absent")


if __name__ == "__main__":
    unittest.main()
