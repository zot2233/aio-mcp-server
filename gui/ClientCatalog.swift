import Foundation

/// 下游 MCP 客户端的显示目录。
///
/// 注意：MCP `initialize.clientInfo.name` 由调用方自报，公开资料没有覆盖所有产品的
/// 稳定名称对照表。这里只做显示启发式与自动化身份过滤，不用于鉴权，也不把匹配结果
/// 宣称为官方客户端 ID。未知客户端统一回退到稳定的 `x-<name>` key。
struct ClientCatalogEntry {
    let key: String
    let label: String
    let needles: [String]
}

enum ClientCatalog {
    /// Qoder CN 在 match 中优先判定；codebuddy 与 workbuddy 保留独立显示名。
    static let entries: [ClientCatalogEntry] = [
        .init(key: "qoder", label: "Qoder", needles: ["qoder"]),
        .init(key: "trae", label: "Trae", needles: ["trae"]),
        .init(key: "workbuddy", label: "WorkBuddy", needles: ["workbuddy", "work buddy", "work-buddy"]),
        .init(key: "codebuddy", label: "CodeBuddy", needles: ["codebuddy", "code buddy", "code-buddy"]),
        .init(key: "claude", label: "Claude", needles: ["claude"]),
        .init(key: "grok", label: "Grok", needles: ["grok"]),
        .init(key: "cursor", label: "Cursor", needles: ["cursor"]),
        .init(key: "codex", label: "Codex", needles: ["codex"]),
        .init(key: "t3code", label: "T3 Code", needles: ["t3 code", "t3-code", "t3code"]),
        .init(key: "minimax", label: "MiniMax", needles: ["minimax", "mavis"]),
        .init(key: "zcode", label: "ZCode", needles: ["zcode", "z code", "z-code"]),
        .init(key: "deepseek", label: "DeepSeek", needles: ["deepseek", "deep seek"]),
        .init(key: "harness", label: "Harness", needles: ["harness"]),
        .init(key: "kilo", label: "Kilo", needles: ["kilo"]),
        .init(key: "kimi", label: "Kimi", needles: ["kimi"]),
        .init(key: "windsurf", label: "Windsurf", needles: ["windsurf"]),
        .init(key: "vscode", label: "VS Code", needles: ["vscode", "vs code"]),
        .init(key: "jetbrains", label: "JetBrains", needles: ["jetbrains"]),
        .init(key: "neovim", label: "Neovim", needles: ["neovim"]),
        .init(key: "zed", label: "Zed", needles: ["zed"]),
        .init(key: "gemini", label: "Gemini", needles: ["gemini"]),
        .init(key: "copilot", label: "Copilot", needles: ["copilot"]),
        .init(key: "doubao", label: "Doubao", needles: ["doubao"]),
        .init(key: "lingma", label: "Lingma", needles: ["lingma"]),
        .init(key: "qwen", label: "Qwen", needles: ["qwen"]),
        .init(key: "xcode", label: "Xcode", needles: ["xcode"]),
    ]

    static func match(_ clientName: String) -> ClientCatalogEntry? {
        let n = clientName.lowercased()
        // 旧口径“qoder + cn”覆盖所有分隔符和 CLI 组合，避免穷举名称变体漏判。
        if n.contains("qoder"), n.contains("cn") {
            return ClientCatalogEntry(key: "qodercn", label: "Qoder CN", needles: [])
        }
        return entries.first { entry in
            entry.needles.contains { n.contains($0) }
        }
    }

    static func key(for clientName: String) -> String? {
        let trimmed = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "?" else { return nil }
        if trimmed.lowercased() == "unknown" { return "unknown" }
        if let hit = match(trimmed) { return hit.key }
        let normalized = trimmed.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "_", with: "-")
        return "x-" + normalized
    }

    static func displayName(for clientName: String, unknownLabel: String) -> String {
        let trimmed = clientName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "?" || trimmed.lowercased() == "unknown" {
            return unknownLabel
        }
        if let hit = match(trimmed) { return hit.label }
        return shortAppName(trimmed)
    }

    static func shortAppName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasSuffix(" manager") else { return trimmed }
        let shortened = String(trimmed.dropLast(" manager".count))
            .trimmingCharacters(in: .whitespaces)
        return shortened.isEmpty ? trimmed : shortened
    }

    static func isOwnClient(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("aio-mcp") || n.contains("aiomcp") || n.contains("aio mcp")
    }

    /// 已确认的 Kimi 电脑操作/浏览器自动化身份。只匹配明确的自动化名称，
    /// 不能用宽泛的 `kimi` 子串隐藏 Kimi Code 等真实 MCP 客户端。
    static func isAutomationClient(_ name: String) -> Bool {
        let n = name.lowercased()
        if n == "kc-via-aio" || n.hasPrefix("kc-via-aio:") { return true }
        if n.contains("kimi computer use") || n.contains("kimi-computer-use") { return true }
        if n.contains("kimicu") || n.contains("kimi-cu") || n.contains("kimi_cu") {
            return true
        }
        if n.contains("kimi browser") || n.contains("kimi-browser") || n.contains("kimi 浏览器") {
            return true
        }
        return false
    }

    /// 传输/代理层与终端宿主都不是终端客户端。
    static func isInfrastructureClient(_ name: String) -> Bool {
        let n = name.lowercased()
        let exact: Set<String> = ["warp", "hyper", "console", "tmux", "screen"]
        if exact.contains(n) { return true }
        return ["adaptor", "adapter", "proxy", "bridge", "relay", "router",
                "gateway", "shim", "hook", "executor", "terminal", "iterm",
                "wezterm", "alacritty", "kitty"].contains { n.contains($0) }
    }

    static func isVisibleDownstream(_ client: String) -> Bool {
        let c = client.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, c != "?" else { return false }
        let low = c.lowercased()
        // 无身份证据的调用不当作客户端，避免下游面板出现「未知客户端」卡片。
        if low == "unknown" { return false }
        if isOwnClient(c) || isAutomationClient(c) || isInfrastructureClient(c) {
            return false
        }
        // 测试/探针/压测。不要按品牌（Kimi、MiniMax、Mavis、local-runtime）排除真实客户端。
        if low.contains("test") || low.contains("probe")
            || low.contains("script") || low.contains("smoke")
            || low.contains("verify") || low.contains("recheck")
            || low.hasPrefix("qa") || low.contains("qa-")
            || low.contains("snap") || low.contains("shot")
            || low.hasPrefix("b2-") || low.contains("benchmark")
            || low.contains("stress") || low == "cap" || low == "raise" {
            return false
        }
        return true
    }

    /// 显示身份选择：MCP clientInfo 优先；缺失/unknown 时才使用对端 App 名。
    /// 适配器/代理类进程不是客户端：优先用拉起它的宿主 App 身份，无宿主证据则不显示。
    /// 不用父进程 App 覆盖脚本、探针等自报身份，避免把 Trae 里运行的脚本误记成 Trae。
    static func preferredRawName(clientName: String?, appName: String?) -> String? {
        let client = (clientName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !client.isEmpty, client != "?", client.lowercased() != "unknown" {
            if !isInfrastructureClient(client) { return client }
        }
        let app = (appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty, app != "?", app.lowercased() != "unknown" else { return nil }
        return app
    }
}

struct DownstreamIDE: Identifiable {
    let key: String
    let name: String
    let upstreams: [String]
    let lastCall: Double
    /// 当前仍连接在 hub 上；与“最近一次工具调用”分开，空闲连接不会被 30 分钟窗隐藏。
    var present: Bool = false
    var id: String { key }
}

struct DownstreamPresence {
    let key: String
    let name: String
    let initializedAt: Double
}

enum DownstreamVisibility {
    /// 当前连接优先，其余按最近调用补齐；最多展示 maxCount 个。
    static func topThree(history: [DownstreamIDE],
                         presence: [DownstreamPresence],
                         now: Double,
                         onlineWindow: Double,
                         hideWindow: Double,
                         maxCount: Int = 3) -> [DownstreamIDE] {
        var merged: [String: DownstreamIDE] = [:]
        for item in history { merged[item.key] = item }
        for item in presence {
            let old = merged[item.key]
            merged[item.key] = DownstreamIDE(
                key: item.key,
                name: item.name,
                upstreams: old?.upstreams ?? [],
                lastCall: max(old?.lastCall ?? 0, item.initializedAt),
                present: true)
        }
        return merged.values
            .filter { $0.present || ($0.lastCall > 0 && now - $0.lastCall <= hideWindow) }
            .sorted { a, b in
                if a.present != b.present { return a.present }
                let aOnline = a.present || (a.lastCall > 0 && now - a.lastCall <= onlineWindow)
                let bOnline = b.present || (b.lastCall > 0 && now - b.lastCall <= onlineWindow)
                if aOnline != bOnline { return aOnline }
                if a.lastCall != b.lastCall { return a.lastCall > b.lastCall }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            .prefix(max(0, maxCount)).map { $0 }
    }
}
