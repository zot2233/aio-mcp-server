import CoreGraphics
import Foundation

enum WindowLayout {
    static let minimumContentSize = CGSize(width: 1100, height: 820)
    static let tolerance: CGFloat = 28
    static let sectionSpacing: CGFloat = 12
    static func detailTopInset(safeAreaTop: CGFloat) -> CGFloat {
        safeAreaTop - 18
    }

    static func detailBottomInset(safeAreaBottom: CGFloat) -> CGFloat {
        max(12, safeAreaBottom + 8)
    }

    static let frameAnimationMinDuration: TimeInterval = 0.28
    static let frameAnimationMaxDuration: TimeInterval = 0.45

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

    static func shouldScheduleFallback(wasTiled: Bool,
                                       isTiled: Bool,
                                       isFullScreen: Bool,
                                       isAnimating: Bool) -> Bool {
        wasTiled && !isTiled && !isFullScreen && !isAnimating
    }

    static func contentSize(preferred: CGSize, maximum: CGSize) -> CGSize {
        guard maximum.width > 0, maximum.height > 0 else { return preferred }
        return CGSize(width: min(preferred.width, maximum.width),
                      height: min(preferred.height, maximum.height))
    }

    /// 开窗目标与窗口最小约束的唯一口径（2026-12-13 复审 R7）。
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
