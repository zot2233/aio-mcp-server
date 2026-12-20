import CoreGraphics
import Foundation

/// 窗口平铺识别的纯几何规则。
///
/// macOS 没有公开的“当前是否半屏平铺”只读属性；这里用窗口 frame 与屏幕可见区域
/// 的接近程度识别左/右半屏和接近整屏的平铺。它是状态转变判据，不是系统私有 API。
enum WindowLayout {
    static let minimumContentSize = CGSize(width: 1100, height: 820)
    static let tolerance: CGFloat = 28
    /// 首页与上游详情页共用的区块纵向节奏（标题卡 → 统计板 → 内容卡）。
    /// 两页曾各写 10 / 16，同一窗口下节奏不一致；统一取 12，与页面水平 12pt 边距同值。
    static let sectionSpacing: CGFloat = 12
    /// 2026-12-12 用户令：内容不再压进窗口圆角区。实测「备忘录」窗口 1280×846pt，
    /// 其内容从窗口顶 92pt 才开始（上面是工具栏区），窗口 17pt 圆角完全落在工具栏区里。
    /// 这里取 safeAreaTop - 18（safeAreaTop 实测 64 → 顶距 46pt），与侧栏首行同高。
    static func detailTopInset(safeAreaTop: CGFloat) -> CGFloat {
        safeAreaTop - 18
    }

    static func detailBottomInset(safeAreaBottom: CGFloat) -> CGFloat {
        max(12, safeAreaBottom + 8)
    }

    /// 全屏/最大化与最小窗口互切的动画时长区间。
    /// 2026-12-06 用户指定 150–250ms；2026-12-07 用户反馈「太快」，放慢到 280–450ms。
    static let frameAnimationMinDuration: TimeInterval = 0.28
    static let frameAnimationMaxDuration: TimeInterval = 0.45


    /// 按切换距离自适应时长：位移越大时长越长，整体锁定在 150–250ms。
    /// 取左右、上下、宽、高四项位移的最大值，除以可见区域对角线归一化，
    /// 使大屏与小屏、宽窗与窄窗的速度感一致（画面每秒位移比例相近）。
    static func frameAnimationDuration(from start: CGRect,
                                       to end: CGRect,
                                       visibleFrame: CGRect) -> TimeInterval {
        let travel = max(abs(end.minX - start.minX),
                         abs(end.minY - start.minY),
                         abs(end.width - start.width),
                         abs(end.height - start.height))
        let diagonal = max(1, hypot(visibleFrame.width, visibleFrame.height))
        let progress = min(1, max(0, travel / diagonal))
        return frameAnimationMinDuration
            + (frameAnimationMaxDuration - frameAnimationMinDuration) * progress
    }

    static func isMaximized(frame: CGRect, visibleFrame: CGRect) -> Bool {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return false }
        return abs(frame.width - visibleFrame.width) <= tolerance
            && abs(frame.height - visibleFrame.height) <= tolerance
            && abs(frame.minX - visibleFrame.minX) <= tolerance
            && abs(frame.maxY - visibleFrame.maxY) <= tolerance
    }

    static func isTiled(frame: CGRect, visibleFrame: CGRect) -> Bool {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return false }
        let width = frame.width
        let height = frame.height
        let nearFullHeight = abs(height - visibleFrame.height) <= tolerance
        let nearFullWidth = abs(width - visibleFrame.width) <= tolerance
        let nearHalfWidth = abs(width - visibleFrame.width / 2) <= tolerance
        let anchoredLeft = abs(frame.minX - visibleFrame.minX) <= tolerance
        let anchoredRight = abs(frame.maxX - visibleFrame.maxX) <= tolerance
        let anchoredTop = abs(frame.maxY - visibleFrame.maxY) <= tolerance
        return nearFullHeight && anchoredTop
            && (nearFullWidth || (nearHalfWidth && (anchoredLeft || anchoredRight)))
    }

    /// 以当前窗口中心为锚计算目标 frame：四条边使用同一个动画进度，
    /// 位移更长的边速度更快，最终同时到达。
    static func shouldScheduleFallback(wasTiled: Bool,
                                       isTiled: Bool,
                                       isFullScreen: Bool,
                                       isAnimating: Bool) -> Bool {
        wasTiled && !isTiled && !isFullScreen && !isAnimating
    }

    /// 首选尺寸保持不变；只有屏幕可见区域确实更小时才降级。
    /// maximum 为 .zero 表示当前拿不到屏幕信息，不猜测着缩小。
    static func contentSize(preferred: CGSize, maximum: CGSize) -> CGSize {
        guard maximum.width > 0, maximum.height > 0 else { return preferred }
        return CGSize(width: min(preferred.width, maximum.width),
                      height: min(preferred.height, maximum.height))
    }

    /// 开窗目标与窗口最小约束的唯一口径（2026-12-13 复审 R7）。
    ///
    /// 原实现三处各算一套：两处开窗用「可见区 − chrome − 40」，最小约束用
    /// 「可见区 − chrome」且两处开窗的最大高度口径也不同（−28−40 对 −80）。
    /// 小屏上窗口会被更宽的 ≥ 约束顶回、贴边出屏。现在统一走这里：
    /// target 与 minimum 都由「可见区 − chrome − 四周留白」推导，保证 minimum ≤ target。
    static func windowSizing(visibleFrame: CGRect,
                             chrome: CGSize,
                             edgeMargin: CGFloat = 8) -> (target: CGSize, minimum: CGSize) {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else {
            return (minimumContentSize, minimumContentSize)
        }
        let maxContent = CGSize(
            width: max(1, visibleFrame.width - max(0, chrome.width) - edgeMargin * 2),
            height: max(1, visibleFrame.height - max(0, chrome.height) - edgeMargin * 2))
        let size = contentSize(preferred: minimumContentSize, maximum: maxContent)
        return (size, size)
    }

    /// 开窗最终 frame 的唯一口径（2026-12-13 复审 P3）。
    ///
    /// 原实现先 `configureWindow` 再搬屏：窗口在随航副屏时，`windowSizing` 读到副屏
    /// 1164×802，把内容压成 1100×约 760；搬到主屏后没有复算，于是「第一次打开是矮窗、
    /// 第二次才 820」。这里把「先定屏、再定尺寸、最后夹进可见区」收成一条纯函数：
    /// 1. 尺寸：由调用方从 `windowSizing` 取同一口径的 content（C-02：尺寸只有这一个源，
    ///    这里不再二次计算，避免开窗与最小约束各算一套）；
    /// 2. 位置：窗口主体已在主屏就保持原位，否则搬到主屏居中；
    /// 3. 夹取：标题栏与左缘必须留在主屏可见区内。
    static func presentedFrame(frame: CGRect,
                               primaryVisible: CGRect,
                               content: CGSize,
                               chrome: CGSize,
                               minimumCoverage: CGFloat = 0.5) -> CGRect {
        guard primaryVisible.width > 0, primaryVisible.height > 0,
              frame.width > 0, frame.height > 0 else { return frame }
        let size = CGSize(width: content.width + max(0, chrome.width),
                          height: content.height + max(0, chrome.height))
        var result = CGRect(origin: frame.origin, size: size)
        if let origin = primaryScreenOrigin(frame: result,
                                            primaryVisible: primaryVisible,
                                            minimumCoverage: minimumCoverage) {
            result.origin = origin
        }
        return clamped(result, into: primaryVisible)
    }

    /// 标题栏（顶边）与左缘留在可见区内：窗口比可见区大时顶边贴可见区上沿、
    /// 左缘贴可见区左沿，保证标题栏永远抓得到（与 MainWindowVisibility 的夹取同规则，
    /// 但以调用方给的可见区为准——开窗时就是主屏可见区）。
    static func clamped(_ frame: CGRect, into visibleFrame: CGRect) -> CGRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0,
              frame.width > 0, frame.height > 0 else { return frame }
        var result = frame
        result.origin.y = frame.height <= visibleFrame.height
            ? min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - frame.height)
            : visibleFrame.maxY - frame.height
        result.origin.x = frame.width <= visibleFrame.width
            ? min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - frame.width)
            : visibleFrame.minX
        return result
    }

    /// 2026-12-13 用户令：主窗口必须落在主显示器（Mac 主屏），不能跑到随航副屏。
    /// 返回需要移动到的原点；窗口已有一半以上落在主屏可见区时返回 nil（保持用户位置）。
    /// 随航副屏（Sidecar）与主屏共用同一个全局坐标空间，窗口一旦被系统摆过去，
    /// 远程查看者就抓不到它——所以开窗时按覆盖率兜底搬回主屏。
    static func primaryScreenOrigin(frame: CGRect,
                                    primaryVisible: CGRect,
                                    minimumCoverage: CGFloat = 0.5) -> CGPoint? {
        guard primaryVisible.width > 0, primaryVisible.height > 0,
              frame.width > 0, frame.height > 0 else { return nil }
        let overlap = frame.intersection(primaryVisible)
        let covered = overlap.isNull ? 0 : max(0, overlap.width) * max(0, overlap.height)
        if covered / (frame.width * frame.height) >= minimumCoverage { return nil }
        return CGPoint(x: (primaryVisible.midX - frame.width / 2).rounded(),
                       y: (primaryVisible.midY - frame.height / 2).rounded())
    }

    static func centeredFrame(in frame: CGRect, targetSize: CGSize) -> CGRect {
        CGRect(x: frame.midX - targetSize.width / 2,
               y: frame.midY - targetSize.height / 2,
               width: targetSize.width,
               height: targetSize.height)
    }

    static func frame(from start: CGRect, to end: CGRect, progress: CGFloat) -> CGRect {
        let t = min(1, max(0, progress))
        if t == 0 { return start }
        if t == 1 { return end }
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        return CGRect(x: lerp(start.minX, end.minX),
                      y: lerp(start.minY, end.minY),
                      width: lerp(start.width, end.width),
                      height: lerp(start.height, end.height))
    }

    /// 双击标题栏的目标：普通/左右半屏窗口去铺满当前屏幕可见区域；
    /// 已铺满或宽高均不小于可见区域时，回到以当前中心为锚的最小窗口。
    /// `minimumFrame` 只用于携带实际窗口 frame 的尺寸（含标题栏等 chrome）。
    static func toggleTarget(current: CGRect,
                             minimumFrame: CGRect,
                             visibleFrame: CGRect) -> CGRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return current }
        let atLeastVisibleSize = current.width >= visibleFrame.width
            && current.height >= visibleFrame.height
        if isMaximized(frame: current, visibleFrame: visibleFrame) || atLeastVisibleSize {
            return centeredFrame(in: current, targetSize: minimumFrame.size)
        }
        return visibleFrame
    }
}
