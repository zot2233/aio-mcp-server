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

    static func isVisibleDownstream(_ client: String) -> Bool {
        let c = client.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, c != "?" else { return false }
        let low = c.lowercased()
        if low == "unknown" { return true }
        if isOwnClient(c) || isAutomationClient(c) { return false }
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
}
