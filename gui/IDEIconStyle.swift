import CoreGraphics

enum IDEIconStyle {
    struct Descriptor: Equatable {
        let light: String?
        let dark: String?
        let symbol: String
        var scale: CGFloat = 32.0 / 28.0
    }

    static let squareDisplaySize: CGFloat = 32

    static let unknownDescriptor = Descriptor(light: "appintent", dark: "appintent-dark",
                                              symbol: "questionmark.app.dashed")

    /// 国际版素材，没有对应 key，保留但禁止绑定（历史坑：intl 深色图曾渲染成近白方块）。
    private static let descriptors: [String: Descriptor] = [
        "qoder": Descriptor(light: "ide-qoder-trim", dark: "ide-qoder-dark-trim", symbol: "q"),
        "qodercn": Descriptor(light: "ide-qodercn-trim", dark: "ide-qodercn-dark-trim", symbol: "q"),
        "trae": Descriptor(light: "ide-trae-trim", dark: "ide-trae-dark-trim",
                           symbol: "chevron.left.forwardslash.chevron.right"),
        "workbuddy": Descriptor(light: "ide-workbuddy-trim", dark: "ide-workbuddy-dark-trim",
                                symbol: "sparkles"),
        "t3code": Descriptor(light: "ide-t3code-trim", dark: "ide-t3code-dark-trim",
                             symbol: "chevron.left.forwardslash.chevron.right"),
        "minimax": Descriptor(light: "ide-minimax-trim", dark: "ide-minimax-dark-trim",
                              symbol: "m.square", scale: 1.25),
        "zcode": Descriptor(light: "ide-zcode-trim", dark: "ide-zcode-dark-trim", symbol: "z.square"),
        "kimi": Descriptor(light: "ide-kimi-trim", dark: "ide-kimi-dark-trim", symbol: "message.circle"),
        "doubao": Descriptor(light: "ide-doubao-trim", dark: "ide-doubao-dark-trim",
                             symbol: "bubble.left.and.bubble.right"),
        "qwen": Descriptor(light: "ide-qwen-trim", dark: "ide-qwen-dark-trim", symbol: "q.circle"),
        "xcode": Descriptor(light: "ide-xcode-trim", dark: "ide-xcode-dark-trim", symbol: "hammer.fill"),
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

    static func descriptor(for key: String) -> Descriptor {
        if key == "unknown" || key.hasPrefix("x-") { return unknownDescriptor }
        return descriptors[key] ?? unknownDescriptor
    }

    static func isKnown(_ key: String) -> Bool {
        descriptors[key] != nil
    }

    static let allResourceNames: [String] = {
        var names: [String] = [unknownDescriptor.light, unknownDescriptor.dark].compactMap { $0 }
        for descriptor in descriptors.values {
            if let light = descriptor.light { names.append(light) }
            if let dark = descriptor.dark { names.append(dark) }
        }
        return names
    }()

    static func visualSize(key: String, slot: CGFloat) -> CGFloat {
        slot * descriptor(for: key).scale
    }
}
