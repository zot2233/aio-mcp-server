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

        if failures == 0 {
            print("PASS IDE icon style: \(checks) checks")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
