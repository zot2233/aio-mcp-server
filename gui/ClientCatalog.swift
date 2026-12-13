import CoreGraphics
import Foundation

struct ClientCatalogEntry {
    let key: String
    let label: String
    let needles: [String]
}

enum ClientCatalog {
    static let entries: [ClientCatalogEntry] = [
        .init(key: "qoder", label: "Qoder", needles: ["qoder"]),
        .init(key: "trae", label: "Trae", needles: ["trae"]),
        .init(key: "workbuddy", label: "WorkBuddy", needles: ["workbuddy", "work buddy", "work-buddy", "work_buddy"]),
        .init(key: "codebuddy", label: "CodeBuddy", needles: ["codebuddy", "code buddy", "code-buddy"]),
        .init(key: "claude", label: "Claude", needles: ["claude"]),
        .init(key: "grok", label: "Grok", needles: ["grok"]),
        .init(key: "cursor", label: "Cursor", needles: ["cursor"]),
        .init(key: "codex", label: "Codex", needles: ["codex"]),
        .init(key: "t3code", label: "T3 Code", needles: ["t3 code", "t3-code", "t3code"]),
        .init(key: "minimax", label: "MiniMax", needles: ["minimax", "mavis"]),
        .init(key: "zcode", label: "ZCode", needles: ["zcode", "z code", "z-code"]),
        .init(key: "dsh", label: "DSH", needles: ["dsh", "dsh-mcp-client", "deepseek harness", "deepseek-harness"]),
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

    static func tokens(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static let denyTokens: Set<String> = ["traefik", "customized", "typescript", "cambridge"]
    private static let shortNeedles: Set<String> = ["trae", "cursor", "zed"]

    private final class Memo<V> {
        private var store: [String: V] = [:]
        private let lock = NSLock()
        func value(_ key: String, _ compute: () -> V) -> V {
            lock.lock()
            defer { lock.unlock() }
            if let v = store[key] { return v }
            let v = compute()
            if store.count > 512 { store.removeAll(keepingCapacity: true) }
            store[key] = v
            return v
        }
    }
    private static let matchMemo = Memo<ClientCatalogEntry?>()
    private static let automationMemo = Memo<Bool>()
    private static let infraMemo = Memo<Bool>()
    private static let visibleMemo = Memo<Bool>()

    static func match(_ clientName: String) -> ClientCatalogEntry? {
        matchMemo.value(clientName) { computeMatch(clientName) }
    }

    private static func computeMatch(_ clientName: String) -> ClientCatalogEntry? {
        let n = clientName.lowercased()
        let toks = tokens(clientName)
        if toks.contains(where: { denyTokens.contains($0) }) { return nil }
        if n.contains("qoder"), n.contains("cn") {
            return ClientCatalogEntry(key: "qodercn", label: "Qoder CN", needles: [])
        }
        return entries.first { entry in
            entry.needles.contains { needle in
                if shortNeedles.contains(needle) {
                    if toks.contains(needle) { return true }
                    if needle == "trae", n.hasPrefix("trae-") || n.hasPrefix("trae_") {
                        return true
                    }
                    return false
                }
                return n.contains(needle)
            }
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

    static func isAutomationClient(_ name: String) -> Bool {
        automationMemo.value(name) {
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
    }

    private static let terminalHosts: Set<String> = ["warp", "hyper", "console", "tmux", "screen"]
    private static let infraTokens: Set<String> = ["adaptor", "adapter", "proxy", "bridge", "relay",
                                                   "router", "gateway", "shim", "hook", "executor",
                                                   "terminal"]

    private static let blacklistedKeys: Set<String> = ["xcode"]

    static func isInfrastructureClient(_ name: String) -> Bool {
        infraMemo.value(name) {
            let toks = tokens(name)
            guard !toks.isEmpty else { return false }
            if toks.contains(where: { terminalHosts.contains($0) }) { return true }
            if toks.contains(where: { $0.hasPrefix("iterm") || $0.hasPrefix("wezterm")
                || $0.hasPrefix("alacritty") }) { return true }
            return toks.contains { infraTokens.contains($0) }
        }
    }

    static func isWhitelisted(_ client: String) -> Bool {
        match(client) != nil
    }

    private static let bannedTokens: Set<String> = ["test", "probe", "script", "smoke", "verify",
                                                    "recheck", "snap", "shot", "benchmark", "stress"]

    static func isVisibleDownstream(_ client: String) -> Bool {
        visibleMemo.value(client) {
            let c = client.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !c.isEmpty, c != "?" else { return false }
            let low = c.lowercased()
            if low == "unknown" { return false }
            if let hit = match(c), blacklistedKeys.contains(hit.key) { return false }
            if isOwnClient(c) || isAutomationClient(c) || isInfrastructureClient(c) {
                return false
            }
            let toks = tokens(c)
            if toks.contains(where: { bannedTokens.contains($0) }) { return false }
            if low.hasPrefix("qa") || low.contains("qa-")
                || low.hasPrefix("b2-") || low == "cap" || low == "raise" {
                return false
            }
            return isWhitelisted(c)
        }
    }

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
    var latestTool: String? = nil
    var recentTools: [String] = []
    var present: Bool = false
    var id: String { key }
}

struct DownstreamPresence {
    let key: String
    let name: String
    let initializedAt: Double
}

enum DownstreamToolHistory {
    static func mergeLatestTools(_ latest: [String: String],
                                 older: [String: String]) -> [String: String] {
        var result = older
        for (key, value) in latest where !value.isEmpty { result[key] = value }
        return result
    }

    static func recentTools(_ lastSeen: [String: Double], limit: Int = 2) -> [String] {
        lastSeen.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.prefix(max(0, limit)).map(\.key)
    }
}

enum ToolListLimit {
    static let initialCount = 5
    static let pageSize = 10

    static func visible<T>(_ items: [T], count: Int) -> [T] {
        Array(items.prefix(max(0, count)))
    }

    static func nextCount(current: Int, total: Int) -> Int {
        min(max(0, total), max(initialCount, current) + pageSize)
    }
}

enum PriorityScale {
    static let minValue = 1
    static let maxValue = 5

    static func normalized(_ raw: Int) -> Int {
        if raw >= minValue && raw <= maxValue { return raw }
        if raw < minValue { return minValue }
        return max(minValue, min(maxValue, 1 + ((raw - 10) * 4 + 45) / 90))
    }
}

enum DownstreamDockLayout {
    static let slotCount = 5
    static let slotGap: CGFloat = 6
    static func slotLeft(_ index: Int) -> CGFloat {
        CGFloat(index) * (IDEIconStyle.squareDisplaySize + slotGap)
    }
}

enum DownstreamVisibility {
    static func topVisible(history: [DownstreamIDE],
                           presence: [DownstreamPresence],
                           now: Double,
                           onlineWindow: Double,
                           hideWindow: Double,
                           maxCount: Int = DownstreamDockLayout.slotCount) -> [DownstreamIDE] {
        var merged: [String: DownstreamIDE] = [:]
        for item in history { merged[item.key] = item }
        for item in presence {
            let old = merged[item.key]
            let hasCallEvidence = (old?.lastCall ?? 0) > 0
                || old?.latestTool != nil
                || !(old?.recentTools.isEmpty ?? true)
                || !(old?.upstreams.isEmpty ?? true)
            guard hasCallEvidence else { continue }
            merged[item.key] = DownstreamIDE(
                key: item.key,
                name: item.name,
                upstreams: old?.upstreams ?? [],
                lastCall: max(old?.lastCall ?? 0, item.initializedAt),
                latestTool: old?.latestTool,
                recentTools: old?.recentTools ?? [],
                present: true)
        }
        return merged.values
            .filter { $0.present || ($0.lastCall > 0 && now - $0.lastCall <= hideWindow) }
            .sorted { a, b in
                if a.present != b.present { return a.present }
                let aHasData = !a.recentTools.isEmpty || a.latestTool != nil
                let bHasData = !b.recentTools.isEmpty || b.latestTool != nil
                if aHasData != bHasData { return aHasData }
                let aOnline = a.present || (a.lastCall > 0 && now - a.lastCall <= onlineWindow)
                let bOnline = b.present || (b.lastCall > 0 && now - b.lastCall <= onlineWindow)
                if aOnline != bOnline { return aOnline }
                if a.lastCall != b.lastCall { return a.lastCall > b.lastCall }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            .prefix(max(0, maxCount)).map { $0 }
    }
}
