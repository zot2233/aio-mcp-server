import CoreGraphics
import Foundation

@main
enum WindowLayoutTestMain {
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
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let leftHalf = CGRect(x: 0, y: 0, width: 720, height: 875)
        let rightHalf = CGRect(x: 720, y: 0, width: 720, height: 875)
        let full = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let floating = CGRect(x: 80, y: 60, width: 1100, height: 820)
        let manualHalf = CGRect(x: 100, y: 40, width: 720, height: 700)
        let manualLarge = CGRect(x: 40, y: 30, width: 1200, height: 820)

        check(WindowLayout.isTiled(frame: leftHalf, visibleFrame: visible), "left half")
        check(WindowLayout.isTiled(frame: rightHalf, visibleFrame: visible), "right half")
        check(WindowLayout.isTiled(frame: full, visibleFrame: visible), "full tile")
        check(!WindowLayout.isTiled(frame: floating, visibleFrame: visible), "floating minimum")
        check(!WindowLayout.isTiled(frame: manualHalf, visibleFrame: visible),
              "manually sized half with top gap")
        check(!WindowLayout.isTiled(frame: manualLarge, visibleFrame: visible),
              "ordinary large window")
        check(WindowLayout.minimumContentSize == CGSize(width: 1100, height: 820),
              "minimum content size is 1100x820")
        // 2026-12-06 用户指定 150–250ms；2026-12-07 用户反馈「太快」，改为 280–450ms。
        // 时长随切换距离自适应（距离越远越长，但不越界）。
        let screenVisible = CGRect(x: 0, y: 0, width: 2560, height: 1410)
        let minimum = CGRect(x: 730, y: 290, width: 1100, height: 820)
        let near = CGRect(x: 735, y: 295, width: 1105, height: 825)
        let far = CGRect(x: 0, y: 0, width: 2560, height: 1410)
        let nearDuration = WindowLayout.frameAnimationDuration(
            from: minimum, to: near, visibleFrame: screenVisible)
        let farDuration = WindowLayout.frameAnimationDuration(
            from: minimum, to: far, visibleFrame: screenVisible)
        check(nearDuration >= WindowLayout.frameAnimationMinDuration
              && nearDuration <= WindowLayout.frameAnimationMaxDuration,
              "short travel duration stays within 280-450ms")
        check(farDuration >= WindowLayout.frameAnimationMinDuration
              && farDuration <= WindowLayout.frameAnimationMaxDuration,
              "long travel duration stays within 280-450ms")
        check(farDuration > nearDuration, "longer travel takes longer")
        check(WindowLayout.frameAnimationMinDuration == 0.28
              && WindowLayout.frameAnimationMaxDuration == 0.45,
              "duration bounds are 280ms and 450ms")
        // 连续切换：以逻辑目标为当前帧反复调用，奇偶次必须严格交替，不产生中间态漂移。
        var current = minimum
        var toggled: [CGRect] = []
        for _ in 0..<6 {
            let next = WindowLayout.toggleTarget(
                current: current, minimumFrame: minimum, visibleFrame: screenVisible)
            toggled.append(next)
            current = next
        }
        check(toggled[0] == screenVisible, "first toggle maximizes")
        check(toggled[1].size == minimum.size
              && abs(toggled[1].midX - minimum.midX) < 0.001,
              "second toggle returns to minimum")
        check(toggled[2] == screenVisible, "third toggle maximizes again")
        check(toggled[3].size == minimum.size, "fourth toggle returns to minimum")
        check(toggled[4] == screenVisible && toggled[5].size == minimum.size,
              "toggle parity stays stable over rapid repeats")

        let large = CGRect(x: 0, y: 0, width: 2560, height: 1400)
        let minimumFrame = CGRect(x: 730, y: 290, width: 1100, height: 820)
        let target = WindowLayout.centeredFrame(
            in: large,
            targetSize: WindowLayout.minimumContentSize)
        check(abs(target.midX - large.midX) < 0.001
              && abs(target.midY - large.midY) < 0.001,
              "fallback keeps the window center fixed")
        check(target.size == WindowLayout.minimumContentSize,
              "centered target uses requested size")
        check(target.minX > large.minX && target.maxX < large.maxX
              && target.minY > large.minY && target.maxY < large.maxY,
              "all four edges move during a large-to-minimum fallback")

        check(WindowLayout.isMaximized(frame: full, visibleFrame: visible),
              "visible-frame maximize is a distinct state")
        check(!WindowLayout.isMaximized(frame: leftHalf, visibleFrame: visible),
              "left half is not maximized")
        check(!WindowLayout.isMaximized(frame: rightHalf, visibleFrame: visible),
              "right half is not maximized")
        let offsetVisible = CGRect(x: 12, y: 34, width: 1280, height: 760)
        check(WindowLayout.isMaximized(frame: offsetVisible, visibleFrame: offsetVisible),
              "maximize follows the current screen visible-frame origin")
        let nearFull = CGRect(x: 0, y: 28, width: 1440, height: 847)
        check(WindowLayout.isMaximized(frame: nearFull, visibleFrame: visible),
              "maximize tolerates AppKit visible-frame rounding")
        check(!WindowLayout.isMaximized(frame: manualLarge, visibleFrame: visible),
              "ordinary large window is not maximized")
        check(!WindowLayout.isMaximized(frame: full, visibleFrame: .zero),
              "zero visible frame cannot be maximized")

        let start = CGRect(x: 100, y: 80, width: 1100, height: 820)
        let end = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let atStart = WindowLayout.frame(from: start, to: end, progress: 0)
        let atMid = WindowLayout.frame(from: start, to: end, progress: 0.5)
        let atEnd = WindowLayout.frame(from: start, to: end, progress: 1)
        check(atStart == start, "interpolation starts exactly at the start frame")
        check(atEnd == end, "interpolation ends exactly at the target frame")
        check(atMid == CGRect(x: 50, y: 40, width: 1270, height: 847.5),
              "t=0.5 uses the same progress for x, y, width and height")
        check(atMid.minX == 50 && atMid.minY == 40
              && atMid.maxX == 1320 && atMid.maxY == 887.5,
              "all four edges advance together toward their endpoints")
        check(WindowLayout.frame(from: start, to: end, progress: -1) == start,
              "negative progress clamps to start")
        check(WindowLayout.frame(from: start, to: end, progress: 2) == end,
              "progress above one clamps to target")

        let ordinaryTarget = WindowLayout.toggleTarget(
            current: floating, minimumFrame: minimumFrame, visibleFrame: visible)
        check(ordinaryTarget == visible,
              "double-click an ordinary window fills the visible frame")
        let leftTarget = WindowLayout.toggleTarget(
            current: leftHalf, minimumFrame: minimumFrame, visibleFrame: visible)
        check(leftTarget == visible,
              "double-click a left tiled window maximizes instead of shrinking")
        let rightTarget = WindowLayout.toggleTarget(
            current: rightHalf, minimumFrame: minimumFrame, visibleFrame: visible)
        check(rightTarget == visible,
              "double-click a right tiled window maximizes instead of shrinking")

        let maximizedMinimum = WindowLayout.centeredFrame(
            in: full, targetSize: minimumFrame.size)
        let maximizedTarget = WindowLayout.toggleTarget(
            current: full, minimumFrame: minimumFrame, visibleFrame: visible)
        check(maximizedTarget == maximizedMinimum,
              "double-click a visible-frame maximized window returns to minimum")
        let oversized = CGRect(x: -120, y: -40, width: 1680, height: 960)
        let oversizedMinimum = WindowLayout.centeredFrame(
            in: oversized, targetSize: minimumFrame.size)
        check(WindowLayout.toggleTarget(
            current: oversized, minimumFrame: minimumFrame, visibleFrame: visible)
              == oversizedMinimum,
              "double-click a window larger than the visible frame returns to minimum")
        check(WindowLayout.toggleTarget(
            current: nearFull, minimumFrame: minimumFrame, visibleFrame: visible)
              == WindowLayout.centeredFrame(in: nearFull, targetSize: minimumFrame.size),
              "near-full visible-frame geometry also toggles back to minimum")
        let widerButShort = CGRect(x: 0, y: 100, width: 1600, height: 800)
        check(WindowLayout.toggleTarget(
            current: widerButShort, minimumFrame: minimumFrame, visibleFrame: visible)
              == visible,
              "only exceeding both visible dimensions counts as oversized")
        check(WindowLayout.toggleTarget(
            current: floating, minimumFrame: minimumFrame, visibleFrame: .zero)
              == floating,
              "invalid visible frame leaves the toggle target unchanged")

        check(WindowLayout.shouldScheduleFallback(wasTiled: true, isTiled: false,
                                                  isFullScreen: false, isAnimating: false),
              "leaving a tiled state through a move schedules fallback")
        check(!WindowLayout.shouldScheduleFallback(wasTiled: false, isTiled: false,
                                                   isFullScreen: false, isAnimating: false),
              "ordinary movement does not schedule fallback")
        check(!WindowLayout.shouldScheduleFallback(wasTiled: true, isTiled: false,
                                                   isFullScreen: true, isAnimating: false),
              "full-screen transitions do not schedule fallback")
        check(!WindowLayout.shouldScheduleFallback(wasTiled: true, isTiled: false,
                                                   isFullScreen: false, isAnimating: true),
              "programmatic frame animation does not retrigger fallback")

        let clamped = WindowLayout.contentSize(
            preferred: WindowLayout.minimumContentSize,
            maximum: CGSize(width: 1200, height: 560))
        check(clamped == CGSize(width: 1100, height: 560),
              "short visible height clamps preferred content height")
        let wideVisible = WindowLayout.contentSize(
            preferred: WindowLayout.minimumContentSize,
            maximum: CGSize(width: 900, height: 700))
        check(wideVisible == CGSize(width: 900, height: 700),
              "small visible width and height both clamp")
        let unlimited = WindowLayout.contentSize(
            preferred: WindowLayout.minimumContentSize,
            maximum: CGSize(width: 2000, height: 1200))
        check(unlimited == WindowLayout.minimumContentSize,
              "large screens keep the preferred content size")
        let invalid = WindowLayout.contentSize(
            preferred: WindowLayout.minimumContentSize,
            maximum: .zero)
        check(invalid == WindowLayout.minimumContentSize,
              "unknown visible geometry does not shrink the window")

        // 2026-12-13 复审 R7：开窗目标与最小约束同源（windowSizing 单出口）。
        let sizing = WindowLayout.windowSizing(
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
            chrome: CGSize(width: 0, height: 28))
        check(sizing.target == WindowLayout.minimumContentSize,
              "large screen keeps the preferred window size")
        check(sizing.minimum == sizing.target,
              "minimum constraint equals the opening target")
        let smallSizing = WindowLayout.windowSizing(
            visibleFrame: CGRect(x: 0, y: 0, width: 900, height: 620),
            chrome: CGSize(width: 0, height: 28))
        check(smallSizing.target.width < WindowLayout.minimumContentSize.width,
              "small screen shrinks the opening target width")
        check(smallSizing.minimum.width <= smallSizing.target.width,
              "minimum never exceeds the opening target on small screens")

        check(WindowLayout.detailTopInset(safeAreaTop: 0) == -18,
              "detail card top aligns with the sidebar navigation row after toolbar removal")
        check(WindowLayout.detailTopInset(safeAreaTop: 20) == 2,
              "safe-area movement is preserved one-for-one")
        check(WindowLayout.detailTopInset(safeAreaTop: 60) == 42,
              "larger safe-area inset moves content below the system title bar")
        check(WindowLayout.detailBottomInset(safeAreaBottom: 0) == 12,
              "bottom keeps a visible margin without a home indicator")
        check(WindowLayout.detailBottomInset(safeAreaBottom: 20) == 28,
              "bottom inset follows the safe area plus spacing")
        // 首页与上游详情页共用同一纵向节奏；两页再各写 10/16 会重新分叉。
        check(WindowLayout.sectionSpacing == 12,
              "home and upstream detail share one section spacing token")

        // 2026-12-13 用户令：主窗口必须落在主显示器，不能跑到随航副屏。
        let primary = CGRect(x: 0, y: 0, width: 2560, height: 1306)
        check(WindowLayout.primaryScreenOrigin(
                frame: CGRect(x: 730, y: 240, width: 1100, height: 820),
                primaryVisible: primary) == nil,
              "window already on the primary screen keeps its position")
        let moved = WindowLayout.primaryScreenOrigin(
            frame: CGRect(x: 1471, y: 1428, width: 1100, height: 820),
            primaryVisible: primary)
        check(moved != nil, "window on the sidecar display is moved back")
        if let moved {
            check(abs(moved.x + 550 - primary.midX) <= 1 && abs(moved.y + 410 - primary.midY) <= 1,
                  "moved window is centered on the primary screen")
        }
        check(WindowLayout.primaryScreenOrigin(
                frame: CGRect(x: 5000, y: 5000, width: 1100, height: 820),
                primaryVisible: primary) != nil,
              "fully off-screen window is also brought back")
        check(WindowLayout.primaryScreenOrigin(
                frame: CGRect(x: 0, y: 0, width: 0, height: 0),
                primaryVisible: primary) == nil,
              "degenerate frame is not moved")

        // 2026-12-13 复审 P3：先落随航副屏、再搬主屏时，尺寸必须按主屏口径复算。
        // 副屏可见区 1164×802 会把内容压成 1100×约 760；搬到主屏后必须是 1100×820。
        let sidecarSized = CGRect(x: 1428, y: -811, width: 1100, height: 760)
        // 2026-12-20 复修 C-02：尺寸只有一个源（windowSizing），presentedFrame 只负责位置与夹取。
        let primaryContent = WindowLayout.windowSizing(
            visibleFrame: primary, chrome: .zero).target
        let presented = WindowLayout.presentedFrame(frame: sidecarSized,
                                                    primaryVisible: primary,
                                                    content: primaryContent,
                                                    chrome: .zero)
        check(presented.size == WindowLayout.minimumContentSize,
              "sidecar window is resized to the primary screen spec (1100x820)")
        check(abs(presented.midX - primary.midX) <= 1 && abs(presented.midY - primary.midY) <= 1,
              "resized window is centered on the primary screen")
        check(presented.minY >= primary.minY - 0.5 && presented.maxY <= primary.maxY + 0.5,
              "resized window stays inside the primary visible area")

        // 已在主屏：位置保持不动，尺寸归一到 1100×820。
        let kept = WindowLayout.presentedFrame(
            frame: CGRect(x: 200, y: 300, width: 1000, height: 700),
            primaryVisible: primary, content: primaryContent, chrome: .zero)
        check(kept.origin == CGPoint(x: 200, y: 300),
              "primary window keeps its origin")
        check(kept.size == WindowLayout.minimumContentSize,
              "primary window is normalized to 1100x820")

        // 标题栏夹取：窗口比可见区大时顶边贴可见区上沿，左缘不出屏。
        let shortVisible = CGRect(x: 40, y: 0, width: 900, height: 620)
        let clampedFrame = WindowLayout.clamped(
            CGRect(x: -40, y: 640, width: 1100, height: 820), into: shortVisible)
        check(abs(clampedFrame.maxY - shortVisible.maxY) <= 0.5,
              "title bar is clamped to the top edge of a short visible area")
        check(abs(clampedFrame.minX - shortVisible.minX) <= 0.5,
              "left edge is clamped into the visible area")
        check(WindowLayout.clamped(CGRect(x: 0, y: 0, width: 0, height: 0),
                                   into: shortVisible) == CGRect(x: 0, y: 0, width: 0, height: 0),
              "degenerate frame is left untouched by the clamp")

        if failures == 0 {
            print("PASS window layout: \(assertions) geometry assertions")
        } else {
            print("FAILED window layout: \(failures)/\(assertions) assertions")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
