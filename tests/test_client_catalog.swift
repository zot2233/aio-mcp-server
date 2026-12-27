import Foundation

@main
enum ClientCatalogTestMain {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func main() {
        let visibleCases = [
            ("Grok Build", "grok"),
            ("cursor", "cursor"),
            ("codex", "codex"),
            ("T3 Code", "t3code"),
            ("WorkBuddy", "workbuddy"),
            ("CodeBuddy", "codebuddy"),
            ("Trae CN", "trae"),
            ("mavis-local-runtime", "minimax"),
            ("zcode", "zcode"),
            ("qoderclicn", "qodercn"),
            ("qoder_cn", "qodercn"),
            ("qodercli-cn", "qodercn"),
            ("qoder", "qoder"),
            ("DeepSeek Harness", "dsh"),
            ("dsh-mcp-client", "dsh"),
            ("Harness AI", "harness"),
            ("Kilo Code", "kilo"),
            ("kimi-code", "kimi"),
            ("QwenWorkCN", "qwen"),
        ]
        for (raw, key) in visibleCases {
            check(ClientCatalog.isVisibleDownstream(raw), "visible: \(raw)")
            check(ClientCatalog.key(for: raw) == key,
                  "key \(raw) -> \(String(describing: ClientCatalog.key(for: raw))) expected \(key)")
        }

        let hidden = ["kc-via-aio", "kc-via-aio:session-1", "KimiCU", "kimi-cu-browser",
                      // 2026-12-10 用户令：Xcode 进黑名单，不再作为下游客户端展示。
                      "Xcode",
                      "kimi_cu_js", "Kimi Computer Use", "Kimi 浏览器", "kimi-browser",
                      "aio-mcp-manager", "verify-client",
                      "quest-mcp-adaptor", "mcp-proxy", "claude-code-bridge",
                      // 许可条款（No Claude）：Claude / Claude Code 不再作为可接入客户端。
                      "Claude", "Claude Code", "claude-code",
                      "qoder-title-hook", "executor-mcp", "unknown",
                      "Terminal", "iTerm2", "Warp", "wezterm",
                      // 白名单外：脚本名、代理名、未收录产品一律不进下游面板。
                      "local-runtime", "retry2", "probe-all",
                      "traefik", "Customized Client", "Cambridge AI"]
        for raw in hidden {
            check(!ClientCatalog.isVisibleDownstream(raw), "hidden: \(raw)")
        }

        // 白名单只按整词匹配：短品牌词不能命中更长的单词。
        check(ClientCatalog.match("Claude Code") == nil, "Claude Code is not a recognized client")
        check(ClientCatalog.match("traefik") == nil, "traefik is not Trae")
        check(ClientCatalog.match("publicized") == nil, "publicized is not Zed")
        check(ClientCatalog.match("precursor") == nil, "precursor is not Cursor")
        check(ClientCatalog.match("curriculum") == nil, "curriculum is not Cursor")
        check(ClientCatalog.match("precursor-cli") == nil, "precursor-cli is not Cursor")
        check(ClientCatalog.match("precursor_ai") == nil, "precursor_ai is not Cursor")
        check(ClientCatalog.match("WorkBuddy")?.key == ClientCatalog.match("work_buddy")?.key,
              "WorkBuddy 与 work_buddy 归一到同一 key")
        check(ClientCatalog.match("TypeScript") == nil, "TypeScript is not a client")

        check(ClientCatalog.isInfrastructureClient("quest-mcp-adaptor"),
              "adaptor is infrastructure")
        check(!ClientCatalog.isInfrastructureClient("Trae CN"),
              "real client is not infrastructure")

        check(ClientCatalog.displayName(for: "qoderclicn", unknownLabel: "Unknown") == "Qoder CN",
              "qoder cn label")
        check(ClientCatalog.displayName(for: "mavis", unknownLabel: "Unknown") == "MiniMax",
              "minimax label")
        check(ClientCatalog.displayName(for: "unknown", unknownLabel: "Unknown") == "Unknown",
              "unknown label")
        check(ClientCatalog.displayName(for: "some-new-client", unknownLabel: "Unknown") == "some-new-client",
              "fallback label")

        check(ClientCatalog.preferredRawName(clientName: "Trae CN", appName: "Trae CN") == "Trae CN",
              "clientInfo wins over matching app")
        check(ClientCatalog.preferredRawName(clientName: "deploy-verify", appName: "Trae CN") == "deploy-verify",
              "script identity must not be overwritten by parent app")
        check(ClientCatalog.preferredRawName(clientName: "unknown", appName: "Trae CN") == "Trae CN",
              "app fallback for unknown client")
        check(ClientCatalog.preferredRawName(clientName: nil, appName: "WorkBuddy") == "WorkBuddy",
              "app fallback for missing clientInfo")
        check(ClientCatalog.preferredRawName(clientName: "unknown", appName: nil) == nil,
              "no identity evidence stays nil")
        check(ClientCatalog.preferredRawName(clientName: "quest-mcp-adaptor",
                                             appName: "Trae CN") == "Trae CN",
              "infrastructure client falls back to host app")
        check(ClientCatalog.preferredRawName(clientName: "quest-mcp-adaptor",
                                             appName: nil) == nil,
              "infrastructure without host app is hidden")

        let now = 10_000.0
        func ide(_ key: String, _ last: Double, present: Bool = false) -> DownstreamIDE {
            DownstreamIDE(key: key, name: key, upstreams: [], lastCall: last, present: present)
        }
        let history = [ide("doubao", now - 60), ide("t3code", now - 120),
                       ide("zcode", now - 180), ide("minimax", now - 240),
                       ide("old", now - 10_000)]
        let onlyRecent = DownstreamVisibility.topVisible(
            history: history, presence: [], now: now,
            onlineWindow: 300, hideWindow: 1800)
        check(onlyRecent.count == 4, "four recent history items kept under the six-icon cap")
        check(onlyRecent.map(\.key) == ["doubao", "t3code", "zcode", "minimax"],
              "recent order: \(onlyRecent.map(\.key))")
        check(onlyRecent.allSatisfy { $0.lastCall > now - 1800 },
              "clients past the offline threshold are excluded")

        let withTrae = DownstreamVisibility.topVisible(
            history: history,
            presence: [DownstreamPresence(key: "trae", name: "Trae", initializedAt: now - 7200)],
            now: now, onlineWindow: 300, hideWindow: 1800)
        // 2026-12-10：只连上、从未调用过的客户端不再进下游列表（否则亮着但工具区只剩「—」）。
        check(withTrae.count == 4, "presence without any call history is not shown")
        check(!withTrae.contains(where: { $0.key == "trae" }),
              "connected-but-silent client is hidden from the downstream dock")
        check(withTrae.first?.key == "doubao",
              "recent history keeps its order when a silent connection is filtered")

        let many = (0..<8).map { ide("c\($0)", now - Double($0 + 1) * 10) }
        let capped = DownstreamVisibility.topVisible(
            history: many, presence: [], now: now,
            onlineWindow: 300, hideWindow: 1800)
        check(capped.count == DownstreamDockLayout.slotCount,
              "icon list never exceeds the fixed dock slot count")
        check(capped.count == 5, "dock keeps five fixed slots")
        check(capped.map(\.key) == ["c0", "c1", "c2", "c3", "c4"],
              "cap keeps the five most recent clients")

        // 固定槽位几何（2026-12-10 用户令）：5 格 + 32pt 图标 + 6pt 间隙 = 184pt 内容宽，
        // 客户端从最左格起占位，第 1 格中心与上方 MCP 图标列同线。
        check(DownstreamDockLayout.slotCount == 5, "dock uses five fixed slots")
        check(DownstreamDockLayout.slotGap == 6, "dock slot gap is 6pt at the standard card width")
        check(DownstreamDockLayout.slotLeft(0) == 0, "first slot starts at the content left edge")
        check(DownstreamDockLayout.slotLeft(1) == 38, "second slot is one pitch right of the first")
        check(DownstreamDockLayout.slotLeft(2) == 76, "third slot keeps a fixed pitch")
        check(DownstreamDockLayout.slotLeft(4) == 152, "last slot keeps a fixed pitch")
        let contentWidth = CGFloat(DownstreamDockLayout.slotCount) * IDEIconStyle.squareDisplaySize
            + CGFloat(DownstreamDockLayout.slotCount - 1) * DownstreamDockLayout.slotGap
        check(contentWidth == 184, "five 32pt slots plus four 6pt gaps fill 184pt exactly")

        let toolHistory = [DownstreamIDE(key: "trae", name: "Trae", upstreams: ["github"],
                                         lastCall: now - 30, latestTool: "mcp_github_search")]
        let mergedTool = DownstreamVisibility.topVisible(
            history: toolHistory,
            presence: [DownstreamPresence(key: "trae", name: "Trae", initializedAt: now)],
            now: now, onlineWindow: 300, hideWindow: 1800).first
        check(mergedTool?.latestTool == "mcp_github_search",
              "presence merge preserves the latest tool name")

        let staleOnline = DownstreamIDE(key: "minimax", name: "MiniMax",
                                        upstreams: ["github"], lastCall: now - 7200,
                                        latestTool: "session_hub_post_handoff")
        let mergedStale = DownstreamVisibility.topVisible(
            history: [staleOnline],
            presence: [DownstreamPresence(key: "minimax", name: "MiniMax", initializedAt: now - 7000)],
            now: now, onlineWindow: 300, hideWindow: 1800).first
        check(mergedStale?.present == true,
              "online client remains visible after the call-history hide window")
        check(mergedStale?.latestTool == "session_hub_post_handoff",
              "stale-but-online client keeps its latest tool through presence merge")
        check(mergedStale?.upstreams == ["github"],
              "stale-but-online client keeps its upstream links")

        // 两个都在线：有调用记录的必须排在「只连上、没调用」之前，
        // 否则空壳卡片会占据首位（用户反馈的「不在线的排在在线前面」）。
        let emptyOnline = DownstreamIDE(key: "qoder", name: "Qoder", upstreams: [],
                                        lastCall: now, present: true)
        let activeOnline = DownstreamIDE(key: "trae", name: "Trae", upstreams: ["github"],
                                         lastCall: now - 60, latestTool: "python3_run",
                                         recentTools: ["python3_run"], present: true)
        let ordered = DownstreamVisibility.topVisible(
            history: [emptyOnline, activeOnline], presence: [],
            now: now, onlineWindow: 300, hideWindow: 1800)
        check(ordered.map(\.key) == ["trae", "qoder"],
              "online client with call history precedes connected-but-silent client")

        let recent = DownstreamToolHistory.recentTools(["alpha": 10, "beta": 30, "gamma": 20])
        check(recent == ["beta", "gamma"], "recent tools are sorted by last call and capped at two")
        let tied = DownstreamToolHistory.recentTools(["z": 10, "a": 10, "m": 10])
        check(tied == ["a", "m"], "equal timestamps use stable tool-name order")
        check(ToolListLimit.visible(Array(0..<46), count: ToolListLimit.initialCount) == [0, 1, 2, 3, 4],
              "large tool catalog initially creates only five rows")
        check(ToolListLimit.nextCount(current: 5, total: 46) == 15,
              "scrolling appends one page without a button")
        check(ToolListLimit.nextCount(current: 45, total: 46) == 46,
              "final page clamps to the remaining tools")
        check(ToolListLimit.visible(Array(0..<3), count: ToolListLimit.initialCount) == [0, 1, 2],
              "small catalog is not truncated")

        // 优先级统一 1..5；旧 10..100 刻度按比例映射且保持排序含义。
        check(PriorityScale.normalized(1) == 1 && PriorityScale.normalized(5) == 5,
              "priority keeps the 1..5 scale")
        check(PriorityScale.normalized(10) == 1, "legacy 10 maps to highest priority 1")
        check(PriorityScale.normalized(40) == 2 && PriorityScale.normalized(50) == 3,
              "legacy mid values map proportionally")
        check(PriorityScale.normalized(70) == 4 && PriorityScale.normalized(100) == 5,
              "legacy 100 maps to lowest priority 5")
        check(PriorityScale.normalized(0) == 1 && PriorityScale.normalized(-3) == 1,
              "out-of-range low clamps to 1")

        if failures == 0 {
            print("PASS client catalog: \(visibleCases.count) visible cases, \(hidden.count) hidden cases, identity/top3/recent-tools/tool-limit cases")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
