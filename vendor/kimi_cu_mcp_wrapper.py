#!/usr/bin/env python3
"""Inject the local KimiCU schema addendum without modifying the signed app bundle."""

import os
import sys
from pathlib import Path

APP_RUNTIME = Path(os.environ.get("KIMI_CU_APP_RUNTIME", "/Applications/KimiCU.app/Contents/Resources/codeact"))
MCP_BINARY = Path(os.environ.get("KIMI_CU_MCP_BINARY", "/Applications/KimiCU.app/Contents/Resources/kimi-cu-mcp"))
OVERLAY = Path.home() / ".kimi-cu" / "codeact-schema-override"
MARKER = "KimiCU local schema addendum"
ADDENDUM = f"""  {MARKER}:
  - Scope: this is a cross-domain contract. app.* refers to native computer-use and tab.* refers to browser-use/WebBridge; their placement in one combined MCP description does not make them the same channel.
  - Performance reads: for plain visible text or simple DOM values, prefer tab.evaluate({{ code }}) with bounded output; use tab.getState()/snapshot for structure and refs; reserve tab.readPage() for full-page extraction when its semantics are required. Never use evaluate to redo a bounded action that refused.
  - Click outcomes are layered, not contradictory. Native AX/semantic targeting (app.click({{ index, snapshot_id }}) or app.click({{ target }}), and app.setValue) depends on a current accessibility-tree observation: role, name/label, value, enabled state, exposed actions, and what SwiftUI/AppKit actually publishes. Keyboard input through app.pressKey instead acts on the current focus and accepts no snapshot_id/window_id/screenshot_id; it is not an AX-snapshot action. A visible control may have no usable AX node, while an off-screen or background control may still have one. Native coordinate/GUI input (app.click({{ x, y, window_id, screenshot_id }})) depends on the exact screenshot and event delivery: window movement or resizing, image scale, occlusion, popovers, animation, and timing can invalidate a target. Those x/y values are pixels of the returned image; pass its window_id and screenshot_id without Retina conversion, and do not confuse them with AX rects in window points. Native app.click does not move the user's physical pointer. WebBridge is a third path: tab.click({{ ref }}) performs a real pointer click on a visible, unobstructed page target, whereas tab.domClick({{ ref }}) is the explicit DOM fallback for an intended hidden/covered target. Do not classify tab.click as AX or DOM pressing.
  - Therefore a coordinate/pointer click can fail while an AX/semantic action on the same control succeeds, and an AX node can be absent or fail while the visible control remains clickable. These results describe different delivery layers, not a contradiction. ok:true means delivery, not task success; verified/effect fields and a single AXPress success are not proof of the intended user-visible outcome. After acting, obtain a fresh screenshot and/or AX state/value read-back that demonstrates the requested result; without it, report UNVERIFIED. Never substitute source-code inference, an action receipt, or a single AXPress success for GUI acceptance. For high-risk actions, use dual-track evidence: inspect the tree and screenshot before acting, then read back state and take a fresh screenshot afterwards.
  - Choose AX/semantic input for structurally stable native buttons, text fields and menus; reading role/name/label/value/state; accessibility activation; and controls whose visual position is unstable but whose current tree node is reliable. Choose app.pressKey for keyboard activation at the current focus, without inventing an AX snapshot dependency. Choose GUI/pointer input for clicks that must land on a specific visual point, pointer/hover/focus behavior, visual layout and occlusion checks, hover/tooltips, drag-and-drop, canvas/map/game/media surfaces, animation, screenshot evidence, and final visual acceptance. For ordinary browser page controls prefer WebBridge tab.* APIs; use native AX for macOS application UI and browser chrome that the extension cannot reach. Switch layers after a no-effect result only after re-observing; never blindly replay an action with uncertain effects.
  - Browser/extension failures are channel-specific. cua.createTab/listBrowserTabs/attachTab and all tab.* page APIs use the local WebBridge HTTP daemon plus a compatible browser extension. The current client detects Edge and Chrome extension installations. If Edge hosts the active extension and Edge closes or its extension disconnects, the WebBridge extension channel is unavailable; this does not make the KimiCU MCP server, the native macOS computer-use channel, or Safari unavailable.
  - Safari can use a separate native application path. cua.getApp("Safari") obtains a native App handle; app.getState()/getScreenshot() and app actions use computer-use over the native runtime socket, independently of the WebBridge extension connection. Edge being closed therefore does not by itself disable Safari native control, but macOS permissions, the running app, and its exposed AX/UI state still apply. Whether the current Safari session is observable/controllable remains UNVERIFIED until a fresh native observation demonstrates it. The current client's extension detection recognizes only Edge and Chrome IDs and establishes no Safari WebBridge support; Safari WebBridge tab.* remains UNVERIFIED and must not be promised or inferred from native Safari control.
  - Report failures with the affected browser and channel, for example CHANNEL_UNAVAILABLE: Edge WebBridge extension or UNVERIFIED: Safari native session. Do not collapse extension_not_connected, native permission/AX failures, a pointer delivery failure, and MCP upstream disconnection into "click failed" or "KimiCU unavailable". To recover WebBridge, tell the user to open KimiCU > Browser Use and click "Diagnose & Connect", then retry; do not restart the local daemon merely because an extension disconnected. If this MCP server itself is disconnected, report that channel unavailable and do not silently start another server or substitute System Events/AppleScript.
"""


def ensure_link(source: Path, destination: Path) -> None:
    if destination.is_symlink():
        if destination.resolve() == source.resolve():
            return
        raise RuntimeError(f"unexpected overlay link: {destination}")
    if destination.exists():
        raise RuntimeError(f"unexpected overlay path: {destination}")
    destination.symlink_to(source)


def build_description(source_description: str) -> str:
    """Append the local contract once, preserving an upstream-provided addendum."""
    if MARKER in source_description:
        return source_description
    return source_description.rstrip() + "\n" + ADDENDUM


def main() -> None:
    if not APP_RUNTIME.is_dir() or not MCP_BINARY.is_file():
        raise RuntimeError("KimiCU runtime or MCP binary is missing")
    OVERLAY.mkdir(parents=True, exist_ok=True)
    for item in APP_RUNTIME.iterdir():
        if item.name != "domains":
            ensure_link(item, OVERLAY / item.name)

    domains = OVERLAY / "domains"
    domains.mkdir(exist_ok=True)
    for item in (APP_RUNTIME / "domains").iterdir():
        if item.name != "browser-use":
            ensure_link(item, domains / item.name)

    browser_use = domains / "browser-use"
    browser_use.mkdir(exist_ok=True)
    for name in ("client", "index.mjs"):
        ensure_link(APP_RUNTIME / "domains" / "browser-use" / name, browser_use / name)

    source_description = APP_RUNTIME / "domains" / "browser-use" / "description.txt"
    description = build_description(source_description.read_text(encoding="utf-8"))
    target_description = browser_use / "description.txt"
    temporary = browser_use / ".description.txt.tmp"
    with temporary.open("w", encoding="utf-8", newline="\n") as handle:
        handle.write(description)
    os.replace(temporary, target_description)

    env = os.environ.copy()
    env["KIMI_CU_CODEACT_HOME"] = str(OVERLAY)
    os.execve(str(MCP_BINARY), [str(MCP_BINARY), *sys.argv[1:]], env)


if __name__ == "__main__":
    main()
