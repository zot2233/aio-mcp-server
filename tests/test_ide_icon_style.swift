import CoreGraphics
import Foundation

@main
enum IDEIconStyleTestMain {
    static var checks = 0
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func close(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
        abs(lhs - rhs) < 0.000_1
    }

    static func main() {
        let slot: CGFloat = 28
        // 默认品牌：28pt 槽位按 32pt 绘制（2026-12-07 用户反馈「Trae 比 MCP 小」）。
        check(close(IDEIconStyle.visualSize(key: "workbuddy", slot: slot), 32),
              "ordinary icons draw at 32pt inside a 28pt slot")
        // MiniMax 素材留白更多，额外补到 1.25 倍。
        check(close(IDEIconStyle.visualSize(key: "minimax", slot: slot), 35),
              "minimax gets extra optical compensation")
        // 未知 key 与自有品牌同一档，不因名字影响几何。
        check(close(IDEIconStyle.visualSize(key: "unknown", slot: slot), 32),
              "unknown key uses the default visual size")
        check(close(IDEIconStyle.visualSize(key: "x-custom-client", slot: slot), 32),
              "x- prefixed keys use the default visual size")

        // 等比：槽位变小时绘制尺寸同比例收缩（侧栏 dock 与列表行共用同一入口）。
        let smallSlot: CGFloat = 16
        for key in ["trae", "qodercn", "doubao", "minimax", "zcode"] {
            let large = IDEIconStyle.visualSize(key: key, slot: slot)
            let small = IDEIconStyle.visualSize(key: key, slot: smallSlot)
            check(close(small, large * (smallSlot / slot)),
                  "\(key) visual size scales proportionally with slot")
        }

        // 28pt 槽位下方形图标绘制边长 = squareDisplaySize（dockTextInset 用它对齐文字左缘）。
        check(IDEIconStyle.squareDisplaySize == 32,
              "squareDisplaySize stays the single dock-alignment constant")

        // 目录里每个 key 都必须有显式描述，不能靠运行时默认分支兜底。
        for entry in ClientCatalog.entries {
            check(IDEIconStyle.isKnown(entry.key), "catalog key \(entry.key) has an explicit descriptor")
            let d = IDEIconStyle.descriptor(for: entry.key)
            check(!d.symbol.isEmpty, "\(entry.key) has an SF Symbol fallback")
            // 深浅必须成对：只配一半会在切换外观时掉回占位图。
            check((d.light == nil) == (d.dark == nil),
                  "\(entry.key) light/dark resources are paired")
        }
        // qoder 与 qoder CN 是两个独立 key，都必须在目录里有描述。
        check(IDEIconStyle.isKnown("qoder"), "qoder has an explicit descriptor")
        check(IDEIconStyle.isKnown("qodercn"), "qodercn has an explicit descriptor")
        // 国际版素材没有对应 key：qoder 只能绑标准版，禁止混用 intl。
        let qoder = IDEIconStyle.descriptor(for: "qoder")
        check(!(qoder.light ?? "").contains("intl") && !(qoder.dark ?? "").contains("intl"),
              "qoder never binds the intl artwork")
        check(qoder.light == "ide-qoder-trim" && qoder.dark == "ide-qoder-dark-trim",
              "qoder keeps the standard trim pair")

        // 未知身份统一走 App Intents 兜底，且不与任何品牌素材混用。
        for unknown in ["unknown", "x-foo", "x-some-client"] {
            let d = IDEIconStyle.descriptor(for: unknown)
            check(d == IDEIconStyle.unknownDescriptor, "\(unknown) falls back to the appintent descriptor")
        }
        check(IDEIconStyle.unknownDescriptor.light == "appintent"
                && IDEIconStyle.unknownDescriptor.dark == "appintent-dark",
              "unknown descriptor points at the appintent pair")

        // 预加载资源清单：唯一、无 intl、包含深浅兜底。
        let names = IDEIconStyle.allResourceNames
        check(Set(names).count == names.count, "resource names are unique")
        check(!names.contains { $0.contains("intl") }, "no intl artwork enters the preload list")
        check(names.contains("appintent") && names.contains("appintent-dark"),
              "appintent pair is preloaded")

        if failures == 0 {
            print("PASS IDE icon style: \(checks) checks")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
