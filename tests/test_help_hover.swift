import Combine
import CoreGraphics
import Foundation

/// AC-6 / AC-7 的确定性测试：
///   ① 文案刷新不依赖几何变化（旧写法把文案写在 onGeometryChange 里，胶囊宽度不变时停更）。
///   ② 帧盒代次隔离：切换上游 reset() 后旧帧不再命中，旧快照被失效探针判为无效。
///   ③ 悬停通道去重：同一位置重复 show 不重复发事件，clear 幂等。
@main
enum HelpHoverTestMain {
    static var failures = 0
    static var assertions = 0

    static func check(_ condition: Bool, _ message: String) {
        assertions += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func main() {
        let box = HelpFrameBox()
        let capsule = CGRect(x: 900, y: 120, width: 92, height: 22)
        let pointer = CGPoint(x: 910, y: 130)

        // ① 正常登记：帧 + 文案都能命中
        box.setFrame(capsule, for: "search_repositories")
        box.setText("继承上游，当前生效 8", for: "search_repositories")
        let first = box.hit(at: pointer)
        check(first != nil, "登记后应命中")
        check(first?.text == "继承上游，当前生效 8", "命中应带文案")
        check(box.isValid(first ?? .none), "当前代次快照应有效")

        // ② 几何不动、只改 limit：文案必须同步（AC-6 的 limit 文案回归点）
        let changed = box.setText("继承上游，当前生效 6", for: "search_repositories")
        check(changed, "文案变化应被记录")
        check(box.hit(at: pointer)?.text == "继承上游，当前生效 6",
              "几何不变时文案仍须更新")
        check(!box.setText("继承上游，当前生效 6", for: "search_repositories"),
              "文案相同时不应重复写入")

        // ②b F-02：文案变化后旧快照失效；活动快照应刷新到新文案
        check(!box.isValid(first ?? .none), "文案变化后旧快照必须判无效")
        let refreshed = box.refreshed(first ?? .none)
        check(refreshed.text == "继承上游，当前生效 6", "活动快照应刷新为新文案")
        check(box.isValid(refreshed), "刷新后的快照应有效")

        // ③ 空文案 = 不显示气泡
        box.setText("", for: "search_repositories")
        let empty = box.hit(at: pointer)
        check(empty?.text == "", "空文案仍命中但文本为空")
        check(!box.isValid(empty ?? .none), "空文案快照必须判为无效（不显示气泡）")
        check(!box.isValid(refreshed), "文案清空后旧刷新快照也必须失效")
        check(box.refreshed(refreshed) == .none, "文案清空后 refreshed 必须返回 none 隐藏气泡")

        // ④ 切换上游：代次前进，旧帧与旧快照全部作废
        box.setText("继承上游，当前生效 6", for: "search_repositories")
        let beforeSwitch = box.hit(at: pointer)
        let generation = box.generation
        box.reset()
        check(box.generation == generation + 1, "reset 应推进代次")
        check(box.hit(at: pointer) == nil, "reset 后旧帧不得再命中（防串上游）")
        check(!box.isValid(beforeSwitch ?? .none), "reset 后旧快照必须被失效探针拒绝")
        check(box.frame(for: "search_repositories") == .zero, "reset 后帧应为零")

        // ⑤ 新上游重新登记同名工具，命中只带新文案
        box.setFrame(capsule, for: "search_repositories")
        box.setText("被钳制：配置 12，生效 8", for: "search_repositories")
        let afterSwitch = box.hit(at: pointer)
        check(afterSwitch?.text == "被钳制：配置 12，生效 8", "新代次应命中新文案")
        check(box.isValid(afterSwitch ?? .none), "新代次快照应有效")

        // ⑤b 边界：工具列表缩小时，已消失工具的帧/文案必须清理，保留工具仍可命中
        let goneRect = CGRect(x: 100, y: 120, width: 92, height: 22)
        let gonePoint = CGPoint(x: 110, y: 130)
        box.setFrame(goneRect, for: "removed_tool")
        box.setText("将被移除", for: "removed_tool")
        let goneSnap = box.hit(at: gonePoint)
        check(goneSnap != nil, "移除前应命中")
        box.retain(["search_repositories"])
        check(box.hit(at: gonePoint) == nil, "retain 后已消失工具不得再命中")
        check(box.frame(for: "removed_tool") == .zero, "retain 后已消失工具帧应清空")
        check(box.refreshed(goneSnap ?? .none) == .none, "被移除工具的快照应失效")
        check(box.hit(at: pointer) != nil, "保留工具帧不应被误删")

        // ⑥ 通道：同一快照不重复发，clear 幂等
        let relay = HelpHoverRelay()
        var received: [HoverSnapshot] = []
        let token = relay.changes.sink { received.append($0) }
        defer { token.cancel() }
        let snap = HoverSnapshot(text: "x", point: pointer, generation: box.generation)
        relay.show(snap)
        relay.show(snap)
        check(received.count == 1, "相同快照不应重复发送，实际 \(received.count)")
        relay.clear()
        relay.clear()
        check(received.count == 2, "clear 应只发一次，实际 \(received.count)")
        check(relay.latest == .none, "clear 后 latest 应为 none")

        // ⑦ F-02：文案变化/清空必须发 updates 通知气泡层刷新
        let notifyBox = HelpFrameBox()
        var updateCount = 0
        let notifyToken = notifyBox.updates.sink { updateCount += 1 }
        defer { notifyToken.cancel() }
        notifyBox.setFrame(capsule, for: "tool")
        notifyBox.setText("a", for: "tool")
        notifyBox.setText("a", for: "tool")
        notifyBox.setText("b", for: "tool")
        notifyBox.setText("", for: "tool")
        check(updateCount == 3, "updates 只在文案变化/清空时发通知")

        print("help_hover: \(assertions) assertions, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
