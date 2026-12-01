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
  - Performance reads: for plain visible text or simple DOM values, prefer tab.evaluate({{ code }}) with bounded output; use tab.getState()/snapshot for structure and refs; reserve tab.readPage() for full-page extraction when its semantics are required. Never use evaluate to redo a bounded action that refused.
  - Reconnect: if extension_connected is false, open a new tab or reopen the browser with the extension enabled and wait about 30 seconds; do not restart the local daemon merely because the extension disconnected.
  - Native MCP fallback: if this MCP server itself is disconnected, report it; only an explicitly approved minimal browser wake-up may use the host System Events fallback. Routine browser-page actions still use the HTTP gateway.
"""


def ensure_link(source: Path, destination: Path) -> None:
    if destination.is_symlink():
        if destination.resolve() == source.resolve():
            return
        raise RuntimeError(f"unexpected overlay link: {destination}")
    if destination.exists():
        raise RuntimeError(f"unexpected overlay path: {destination}")
    destination.symlink_to(source)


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
    description = source_description.read_text(encoding="utf-8")
    if MARKER not in description:
        description = description.rstrip() + "\n" + ADDENDUM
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
