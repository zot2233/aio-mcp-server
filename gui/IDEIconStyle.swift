import CoreGraphics

/// 下游 IDE 图标的单一描述表与几何入口。
///
/// 每个 `ClientCatalog` key 都必须在这里有一条描述：浅色资源、深色资源、无 PNG 时的
/// SF Symbol 兜底。未知客户端（`unknown` / `x-*`）统一走 App Intents 图标。
/// 图标几何只在 `visualSize(key:slot:)` 一个入口换算：布局槽位（slot）永远不变，
/// 绘制边长由它推导，超出槽位的部分向两侧对称溢出，不撑高行高。
enum IDEIconStyle {
    /// 一个 key 的完整图标描述。
    struct Descriptor: Equatable {
        /// 浅色外观的 PNG 资源基名（不含 .png）；nil 表示没有品牌素材。
        let light: String?
        /// 深色外观的 PNG 资源基名；必须与 light 成对出现。
        let dark: String?
        /// 无 PNG 时的 SF Symbol 兜底，保证任何 key 都不会留空白。
        let symbol: String
        /// 相对布局槽位的绘制比例。默认 32/28：方形裁边素材在 28pt 槽位画到 32pt，
        /// 与同列上游 MCP 图标视觉同尺寸（2026-12-07 用户反馈「Trae 比 MCP 小」）。
        var scale: CGFloat = 32.0 / 28.0
    }

    /// 方形图标在 28pt 槽位下的绘制边长（侧栏 dock 文字左缘也用它对齐）。
    static let squareDisplaySize: CGFloat = 32

    /// 未知客户端统一兜底：App Intents 图标，不猜品牌、不留空白。
    static let unknownDescriptor = Descriptor(light: "appintent", dark: "appintent-dark",
                                              symbol: "questionmark.app.dashed")

    /// 全量映射。测试逐条断言 ClientCatalog 的每个 key 都在此出现。
    ///
    /// qoder 必须使用 `ide-qoder-trim` / `ide-qoder-dark-trim`；`ide-qoder-intl-*` 是
    /// 国际版素材，没有对应 key，保留但禁止绑定（历史坑：intl 深色图曾渲染成近白方块）。
    private static let descriptors: [String: Descriptor] = [
        // 有品牌 PNG 的客户端（浅/深成对）。
        "qoder": Descriptor(light: "ide-qoder-trim", dark: "ide-qoder-dark-trim", symbol: "q"),
        "qodercn": Descriptor(light: "ide-qodercn-trim", dark: "ide-qodercn-dark-trim", symbol: "q"),
        "trae": Descriptor(light: "ide-trae-trim", dark: "ide-trae-dark-trim",
                           symbol: "chevron.left.forwardslash.chevron.right"),
        "workbuddy": Descriptor(light: "ide-workbuddy-trim", dark: "ide-workbuddy-dark-trim",
                                symbol: "sparkles"),
        "t3code": Descriptor(light: "ide-t3code-trim", dark: "ide-t3code-dark-trim",
                             symbol: "chevron.left.forwardslash.chevron.right"),
        // MiniMax 素材内部留白更多（深色版图形约占 0.74），额外补到 1.25 倍后与 WorkBuddy 等大。
        "minimax": Descriptor(light: "ide-minimax-trim", dark: "ide-minimax-dark-trim",
                              symbol: "m.square", scale: 1.25),
        // ZCode 品牌标本身就是深色瓦片（黑底白 Z）。2026-12-13 之前深色素材是它的
        // 反色版（浅底黑 Z），暗色卡上读成一块白色占位图；深色模式直接用品牌标，不做反色。
        "zcode": Descriptor(light: "ide-zcode-trim", dark: "ide-zcode-dark-trim", symbol: "z.square"),
        "kimi": Descriptor(light: "ide-kimi-trim", dark: "ide-kimi-dark-trim", symbol: "message.circle"),
        "doubao": Descriptor(light: "ide-doubao-trim", dark: "ide-doubao-dark-trim",
                             symbol: "bubble.left.and.bubble.right"),
        "qwen": Descriptor(light: "ide-qwen-trim", dark: "ide-qwen-dark-trim", symbol: "q.circle"),
        "xcode": Descriptor(light: "ide-xcode-trim", dark: "ide-xcode-dark-trim", symbol: "hammer.fill"),
        // 暂无官方 PNG 的已知客户端：显式 SF Symbol，不再落回「电脑」通用图标。
        "codebuddy": Descriptor(light: nil, dark: nil, symbol: "sparkles"),
        "claude": Descriptor(light: nil, dark: nil, symbol: "brain"),
        "grok": Descriptor(light: nil, dark: nil, symbol: "xmark.circle"),
        "cursor": Descriptor(light: nil, dark: nil, symbol: "cursorarrow"),
        "codex": Descriptor(light: nil, dark: nil, symbol: "chevron.left.forwardslash.chevron.right"),
        "dsh": Descriptor(light: "ide-dsh-trim", dark: "ide-dsh-dark-trim", symbol: "shippingbox"),
        "deepseek": Descriptor(light: nil, dark: nil, symbol: "water.waves"),
        "harness": Descriptor(light: nil, dark: nil, symbol: "shippingbox"),
        "kilo": Descriptor(light: nil, dark: nil, symbol: "k.circle"),
        "windsurf": Descriptor(light: nil, dark: nil, symbol: "wind"),
        "vscode": Descriptor(light: nil, dark: nil, symbol: "chevron.left.forwardslash.chevron.right"),
        "jetbrains": Descriptor(light: nil, dark: nil, symbol: "hammer"),
        "neovim": Descriptor(light: nil, dark: nil, symbol: "terminal"),
        "zed": Descriptor(light: nil, dark: nil, symbol: "bolt"),
        "gemini": Descriptor(light: nil, dark: nil, symbol: "sparkles.rectangle.stack"),
        "copilot": Descriptor(light: nil, dark: nil, symbol: "robot"),
        "lingma": Descriptor(light: nil, dark: nil, symbol: "wand.and.stars"),
    ]

    /// 已知 key 的描述；`unknown` / `x-*` 返回统一兜底，调用方无需再分支。
    static func descriptor(for key: String) -> Descriptor {
        if key == "unknown" || key.hasPrefix("x-") { return unknownDescriptor }
        return descriptors[key] ?? unknownDescriptor
    }

    /// 是否为目录里显式登记过的 key（未知 key 走兜底，测试用来区分覆盖缺口）。
    static func isKnown(_ key: String) -> Bool {
        descriptors[key] != nil
    }

    /// 所有会从 bundle 读取的 PNG 资源基名（含未知兜底），供渲染层一次性预加载。
    static let allResourceNames: [String] = {
        var names: [String] = [unknownDescriptor.light, unknownDescriptor.dark].compactMap { $0 }
        for descriptor in descriptors.values {
            if let light = descriptor.light { names.append(light) }
            if let dark = descriptor.dark { names.append(dark) }
        }
        return names
    }()

    /// 唯一几何入口：给定布局槽位边长，返回实际绘制边长。
    /// 调用方按目标尺寸直接渲染位图（不再画小图再 scaleEffect 放大），避免位图插值发虚。
    static func visualSize(key: String, slot: CGFloat) -> CGFloat {
        slot * descriptor(for: key).scale
    }
}
