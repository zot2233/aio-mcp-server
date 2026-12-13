import CoreGraphics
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

    /// 名称拆词：小写后按非字母数字切分。短品牌词必须整词命中，
    /// 否则 traefik→Trae、Customized→Zed、Cambridge→bridge 这类子串误判会一直存在。
    static func tokens(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// 已知子串误判：名字里含这些整词时不做品牌匹配
    /// （traefik≠Trae、Customized≠Zed、TypeScript≠脚本探针）。
    private static let denyTokens: Set<String> = ["traefik", "customized", "typescript", "cambridge"]
    /// 短词只在独立 token 或明确连接形式中命中，避免误识别普通单词。
    private static let shortNeedles: Set<String> = ["trae", "cursor", "zed"]

    /// 2026-12-07：分类函数在每一行、每一次 body 都会被调用；原来每次都 lowercased +
    /// 切词 + 重建 Set。客户端名的取值集合很小，按输入字符串记一次结果即可。
    /// 主线程渲染与后台日志解析都会调用，故加锁；条目上限防止探针名无限增长。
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
        // 旧口径“qoder + cn”覆盖所有分隔符和 CLI 组合（qodercli-cn / qoderclicn）。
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

    /// 已确认的 Kimi 电脑操作/浏览器自动化身份。只匹配明确的自动化名称，
    /// 不能用宽泛的 `kimi` 子串隐藏 Kimi Code 等真实 MCP 客户端。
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

    /// 终端宿主整词与代理/传输层词：常量集合只建一次，不再每次调用重建。
    private static let terminalHosts: Set<String> = ["warp", "hyper", "console", "tmux", "screen"]
    private static let infraTokens: Set<String> = ["adaptor", "adapter", "proxy", "bridge", "relay",
                                                   "router", "gateway", "shim", "hook", "executor",
                                                   "terminal"]

    /// 用户明确拉黑的客户端 key：即使曾自报身份也不进下游面板（2026-12-10 用户令：Xcode）。
    private static let blacklistedKeys: Set<String> = ["xcode"]

    /// 传输/代理层与终端宿主都不是终端客户端。
    static func isInfrastructureClient(_ name: String) -> Bool {
        infraMemo.value(name) {
            let toks = tokens(name)
            guard !toks.isEmpty else { return false }
            if toks.contains(where: { terminalHosts.contains($0) }) { return true }
            // 终端宿主允许带版本后缀（iterm2 / kitty.app 等）。
            if toks.contains(where: { $0.hasPrefix("iterm") || $0.hasPrefix("wezterm")
                || $0.hasPrefix("alacritty") }) { return true }
            // 代理/传输层词按整词判定：Cambridge 里含 bridge 不代表它是代理。
            return toks.contains { infraTokens.contains($0) }
        }
    }

    /// 客户端白名单：自报名称千奇百怪（probe-*、retry2、临时脚本名），
    /// 黑名单永远补不完。下游面板只放行目录里收录的 AI 编程客户端。
    static func isWhitelisted(_ client: String) -> Bool {
        match(client) != nil
    }

    /// 测试/探针/压测整词：此前 contains("script") 会把 TypeScript 一类真实客户端误杀。
    private static let bannedTokens: Set<String> = ["test", "probe", "script", "smoke", "verify",
                                                    "recheck", "snap", "shot", "benchmark", "stress"]

    static func isVisibleDownstream(_ client: String) -> Bool {
        visibleMemo.value(client) {
            let c = client.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !c.isEmpty, c != "?" else { return false }
            let low = c.lowercased()
            // 无身份证据的调用不当作客户端，避免下游面板出现「未知客户端」卡片。
            if low == "unknown" { return false }
            if let hit = match(c), blacklistedKeys.contains(hit.key) { return false }
            if isOwnClient(c) || isAutomationClient(c) || isInfrastructureClient(c) {
                return false
            }
            // 测试/探针/压测按整词判定；品牌词（Kimi、MiniMax、Mavis）仍不排除。
            let toks = tokens(c)
            if toks.contains(where: { bannedTokens.contains($0) }) { return false }
            if low.hasPrefix("qa") || low.contains("qa-")
                || low.hasPrefix("b2-") || low == "cap" || low == "raise" {
                return false
            }
            // 白名单准入：目录未收录的客户端一律不进下游面板。
            return isWhitelisted(c)
        }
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
    /// 最近一次真实 tool_call 的工具名；当前连接合并时也必须保留。
    var latestTool: String? = nil
    /// 最近两个不同工具，按最后调用时间倒序展示。
    var recentTools: [String] = []
    /// 当前仍连接在 hub 上；与“最近一次工具调用”分开，空闲连接不会被 30 分钟窗隐藏。
    var present: Bool = false
    var id: String { key }
}

struct DownstreamPresence {
    let key: String
    let name: String
    let initializedAt: Double
}

enum DownstreamToolHistory {
    /// 跨日补查时，旧日志只用于补 latestTool，不把离线客户端重新带回可见列表。
    static func mergeLatestTools(_ latest: [String: String],
                                 older: [String: String]) -> [String: String] {
        var result = older
        for (key, value) in latest where !value.isEmpty { result[key] = value }
        return result
    }

    /// 从“工具名 → 最后调用时间”取最近两个不同工具，避免视图渲染时重扫日志。
    static func recentTools(_ lastSeen: [String: Double], limit: Int = 2) -> [String] {
        lastSeen.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.prefix(max(0, limit)).map(\.key)
    }
}

/// 多工具详情首屏只实例化少量工具行；展开后仍可访问全部工具。
enum ToolListLimit {
    static let initialCount = 5
    /// 每次向下滚动追加的行数；用户看不到加载过程，只看到列表继续延伸。
    static let pageSize = 10

    static func visible<T>(_ items: [T], count: Int) -> [T] {
        Array(items.prefix(max(0, count)))
    }

    static func nextCount(current: Int, total: Int) -> Int {
        min(max(0, total), max(initialCount, current) + pageSize)
    }
}

/// 队列优先级统一刻度：连续整数 1..5，数值越小越先执行。
/// 旧 10/20/.../100 刻度按区间比例映射，保持排序含义不变。
enum PriorityScale {
    static let minValue = 1
    static let maxValue = 5

    static func normalized(_ raw: Int) -> Int {
        if raw >= minValue && raw <= maxValue { return raw }
        if raw < minValue { return minValue }
        return max(minValue, min(maxValue, 1 + ((raw - 10) * 4 + 45) / 90))
    }
}

/// 下游图标行的「固定槽位」几何（纯数值，供侧栏视图与 Swift 用例共用）。
///
/// 2026-12-10 用户令：图标占固定位——客户端从最左格起依次填充，不足 5 个时右侧留空槽；
/// 亮起第 4、5 个客户端不得让前几个图标位移（旧版按人数均分 Spacer，3→4 个时全部重排）。
/// 卡片内容宽 184pt = 5×32pt 图标 + 4×6pt 间隙，左右边距各 28pt。
enum DownstreamDockLayout {
    /// 固定槽位数，同时也是下游图标的显示上限（与 `DownstreamVisibility.topVisible` 上限一致）。
    static let slotCount = 5
    /// 槽间距：内容宽恰为 184pt 时成立。实际布局用等宽 Spacer 自适应，
    /// 卡片变宽/变窄时各间隙等比伸缩，左右边距仍相等、首格位置不变。
    static let slotGap: CGFloat = 6
    /// 第 index 格左缘相对卡片内容左缘的 x（内容宽 184 时依次为 0 / 38 / 76 / 114 / 152）。
    static func slotLeft(_ index: Int) -> CGFloat {
        CGFloat(index) * (IDEIconStyle.squareDisplaySize + slotGap)
    }
}

enum DownstreamVisibility {
    /// 只保留仍在离线时间阈值内的客户端（或当前已连接），在线优先；
    /// 最多展示 maxCount 个，默认上限 5（侧栏固定 5 个槽位）。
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
            // 2026-12-10 用户令：只连上、从未调用过的客户端不进下游列表——
            // 亮着却没有任何工具调用记录（卡片只见「—」）是误导性在线态。
            // 已有调用历史的空闲连接仍按 2026-12-07 口径保留（连接不吃 30 分钟隐藏窗）。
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
                // 连接状态优先：在线始终排在离线之前。
                if a.present != b.present { return a.present }
                // 同为在线时，有真实调用记录的排在「只连上、没调用」之前，
                // 否则空壳客户端会占据首位，看起来像「离线的排在在线前面」。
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
