# -*- coding: utf-8 -*-
"""直接编译首页真实的 ticket 合并方法，覆盖跨重启与迟到结果身份。"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "gui" / "AIOMCPManager.swift"


def extract_block(text, marker):
    start = text.index(marker)
    brace = text.index("{", start)
    depth = 0
    in_string = False
    escaped = False
    for pos in range(brace, len(text)):
        ch = text[pos]
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            continue
        if ch == '"':
            in_string = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[start:pos + 1]
    raise AssertionError(f"未闭合代码块: {marker}")


@unittest.skipUnless(shutil.which("swiftc") and shutil.which("xcrun"),
                     "本机没有 swiftc/xcrun")
class CallLogMergeTest(unittest.TestCase):
    def test_ticket_generation_and_client_identity(self):
        text = SOURCE.read_text(encoding="utf-8")
        blocks = [
            extract_block(text, "private enum CallState"),
            extract_block(text, "private func phaseRank"),
            extract_block(text, "private func isTerminalPhase"),
            extract_block(text, "private func callState"),
            extract_block(text, "private func mergeByTicket"),
        ]
        harness = r'''
import Foundation

struct LogEvent {
    var id: String
    var epoch: Double
    let event: String
    let status: String?
    let state: String?
    let finished: Bool?
    let resultIsError: Bool?
    let ok: Bool?
    var durationMs: Double?
    var clientName: String?
    var clientVersion: String?
    var bootID: String?
    let ticket: Int?

    init(id: String, epoch: Double, event: String, status: String? = nil,
         state: String? = nil, finished: Bool? = nil, resultIsError: Bool? = nil,
         ok: Bool? = nil, durationMs: Double? = nil, clientName: String? = nil,
         clientVersion: String? = nil, ticket: Int? = 7, bootID: String? = "boot-a") {
        self.id = id; self.epoch = epoch; self.event = event; self.status = status
        self.state = state; self.finished = finished; self.resultIsError = resultIsError
        self.ok = ok; self.durationMs = durationMs
        self.clientName = clientName; self.clientVersion = clientVersion
        self.ticket = ticket
        self.bootID = bootID
    }
}

struct MergeProbe {
''' + "\n".join(blocks) + r'''
    func run() {
        let first = LogEvent(id: "a", epoch: 1, event: "tool_call", status: "timeout_pending",
                             clientName: "Trae CN", clientVersion: "1")
        let late = LogEvent(id: "b", epoch: 2, event: "late_result", status: "ok", ok: true)
        var rows = mergeByTicket([first, late])
        precondition(rows.count == 1, "同一次调用应合并")
        precondition(callState(rows[0]) == .ok, "成功补取应覆盖超时")
        precondition(rows[0].clientName == "Trae CN", "补取事件不得丢失下游身份")

        let secondBoot = LogEvent(id: "c", epoch: 3, event: "tool_call", status: "ok", ok: true,
                                  bootID: "boot-b")
        let crossed = [first, secondBoot]
        rows = mergeByTicket(crossed)
        precondition(rows.count == 2, "重启后相同 ticket 必须拆成不同调用")

        let enqueue = LogEvent(id: "d", epoch: 4, event: "queue_enqueue")
        let next = LogEvent(id: "e", epoch: 5, event: "tool_call", status: "ok", ok: true)
        rows = mergeByTicket([first, enqueue, next])
        precondition(rows.count == 2, "同服务内再次 enqueue 应另起一行")
        print("call log merge: PASS")
    }
}

@main struct Main {
    static func main() { MergeProbe().run() }
}
'''
        with tempfile.TemporaryDirectory(prefix="aio-log-merge-") as td:
            source = os.path.join(td, "probe.swift")
            binary = os.path.join(td, "probe")
            Path(source).write_text(harness, encoding="utf-8")
            proc = subprocess.run(
                ["xcrun", "swiftc", "-parse-as-library", "-sdk", subprocess.check_output(
                    ["xcrun", "--show-sdk-path"], text=True).strip(),
                 source, "-o", binary],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                universal_newlines=True, timeout=180)
            self.assertEqual(proc.returncode, 0, proc.stdout)
            run = subprocess.run([binary], stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, text=True, timeout=20)
            self.assertEqual(run.returncode, 0, run.stdout)
            self.assertIn("PASS", run.stdout)


if __name__ == "__main__":
    unittest.main()
