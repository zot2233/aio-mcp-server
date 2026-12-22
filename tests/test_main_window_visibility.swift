import CoreGraphics
import Foundation

/// AC-4：主窗口不得恢复到不可见区域。
/// 判据来自 spec：模拟 (-410,31)、屏幕右侧外、屏幕下方外三组 frame，
/// 打开/定位后标题栏与拖动区进入至少一个屏幕的 visibleFrame，且尺寸不变；
/// 正常屏幕内坐标逐点保持不变；跨屏窗口不被拉回主屏。
@main
enum MainWindowVisibilityTestMain {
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
        // 本机主屏实测口径：2560×1440，菜单栏 25pt。
        let main = CGRect(x: 0, y: 0, width: 2560, height: 1415)
        let side = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let screens = [main, side]

        // ① 左侧屏外：origin.x = -410
        let leftOff = CGRect(x: -410, y: 31, width: 1100, height: 820)
        // 单屏场景：本机主屏 2560 宽，x=-410 时左侧拖动区被裁掉。
        // 多屏场景（下面 ⑤）里同一 frame 落在副屏内则必须原样保留。
        let leftFixed = MainWindowVisibility.adjustedFrame(leftOff, visibleFrames: [main])
        check(leftFixed == CGRect(x: 0, y: 31, width: 1100, height: 820),
              "左侧屏外应把 x 钳到 0，y 不动，得到 \(leftFixed)")
        check(leftFixed.size == leftOff.size, "钳制不得改变尺寸")

        // ② 右侧屏外：窗口右缘超出屏幕右缘，拖动区不足 220pt
        let rightOff = CGRect(x: 2400, y: 300, width: 1100, height: 820)
        let rightFixed = MainWindowVisibility.adjustedFrame(rightOff, visibleFrames: [main])
        check(rightFixed == CGRect(x: 1460, y: 300, width: 1100, height: 820),
              "右侧屏外应把 x 钳到 screen.maxX - width，得到 \(rightFixed)")
        check(rightFixed.size == rightOff.size, "右侧钳制不得改变尺寸")

        // ③ 屏幕下方外：窗口整体落在 y < 0
        let belowOff = CGRect(x: 300, y: -900, width: 1100, height: 820)
        let belowFixed = MainWindowVisibility.adjustedFrame(belowOff, visibleFrames: [main])
        check(belowFixed == CGRect(x: 300, y: 0, width: 1100, height: 820),
              "屏幕下方外应把 y 钳到 0，得到 \(belowFixed)")
        check(belowFixed.size == belowOff.size, "下方钳制不得改变尺寸")

        // ④ 正常屏幕内坐标：逐点不变（不得被"顺手居中"）
        let inside = CGRect(x: 120, y: 90, width: 1100, height: 820)
        check(MainWindowVisibility.adjustedFrame(inside, visibleFrames: screens) == inside,
              "屏内坐标必须逐点保持不变")

        // ⑤ 副屏上的窗口不得被拉回主屏
        let onSide = CGRect(x: -1800, y: 120, width: 1100, height: 820)
        check(MainWindowVisibility.adjustedFrame(onSide, visibleFrames: screens) == onSide,
              "副屏窗口必须留在副屏")

        // ⑥ 拿不到屏幕信息时不猜：原样返回
        check(MainWindowVisibility.adjustedFrame(leftOff, visibleFrames: []) == leftOff,
              "无屏幕信息时不得改 frame")
        check(MainWindowVisibility.adjustedFrame(leftOff,
                                                 visibleFrames: [CGRect.zero]) == leftOff,
              "屏幕区域为 0 时不得改 frame")

        // ⑦ 钳制后的 frame 至少在一块的 visibleFrame 内可抓标题栏
        for fixed in [leftFixed, rightFixed, belowFixed] {
            let summary = "固定后的 \(fixed)"
            let insideSomeScreen = screens.contains { screen in
                let top = CGRect(x: screen.minX, y: fixed.maxY - 28, width: screen.width, height: 28)
                return !top.intersection(screen).isNull
                    && top.intersection(screen).height + 0.5 >= 28
                    && !CGRect(x: fixed.minX, y: screen.minY, width: 220, height: screen.height)
                        .intersection(screen).isNull
            }
            check(insideSomeScreen, "标题栏与拖动区必须落在某个可见区内：\(summary)")
        }

        print("main_window_visibility: \(assertions) assertions, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
