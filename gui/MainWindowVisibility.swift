import CoreGraphics
import Foundation

// 说明：本类型原先内联在 AIOMCPManagerApp.swift 里，因为该文件含 @main 入口，
// 任何测试都无法与它一起链接。抽成独立文件后 tests/test_main_window_visibility.swift
// 可以真实编译并断言屏外钳制行为（AC-4）。

/// 主窗口打开/恢复时的纯几何修正。只在顶部拖动区域不足以抓取时移动窗口，
/// 不改变尺寸；屏幕内且标题栏可抓的 frame 必须逐点保持不变。
enum MainWindowVisibility {
    static let dragWidth: CGFloat = 220
    static let dragHeight: CGFloat = 28

    static func adjustedFrame(_ frame: CGRect, visibleFrames: [CGRect]) -> CGRect {
        let screens = visibleFrames.filter { $0.width > 0 && $0.height > 0 }
        guard !screens.isEmpty else { return frame }
        // 任一屏幕已有完整可拖动区域就不动，避免跨屏窗口被强行拉回主屏。
        if screens.contains(where: { hasUsableDragRegion(frame, in: $0) }) {
            return frame
        }
        let screen = preferredScreen(for: frame, in: screens)
        var result = frame
        if !hasUsableLeadingEdge(frame, in: screen) {
            let requiredWidth = min(dragWidth, frame.width, screen.width)
            if frame.width <= screen.width {
                result.origin.x = clamp(frame.minX, screen.minX, screen.maxX - frame.width)
            } else {
                // 窗口比屏幕宽时仍把左上角拖动区留在屏内。
                result.origin.x = clamp(frame.minX, screen.minX,
                                        screen.maxX - requiredWidth)
            }
        }
        if !hasUsableTopEdge(frame, in: screen) {
            if frame.height <= screen.height {
                result.origin.y = clamp(frame.minY, screen.minY, screen.maxY - frame.height)
            } else {
                // 窗口比屏幕高时顶边对齐 visibleFrame.maxY，确保标题栏仍可拖动。
                result.origin.y = screen.maxY - frame.height
            }
        }
        return result
    }

    private static func hasUsableDragRegion(_ frame: CGRect, in screen: CGRect) -> Bool {
        hasUsableLeadingEdge(frame, in: screen) && hasUsableTopEdge(frame, in: screen)
    }

    private static func hasUsableLeadingEdge(_ frame: CGRect, in screen: CGRect) -> Bool {
        let requiredWidth = min(dragWidth, frame.width, screen.width)
        guard requiredWidth > 0 else { return false }
        let leading = CGRect(x: frame.minX, y: screen.minY,
                             width: min(dragWidth, frame.width), height: screen.height)
        let visibleWidth = leading.intersection(screen).width
        return !leading.intersection(screen).isNull
            && visibleWidth + 0.5 >= requiredWidth
    }

    private static func hasUsableTopEdge(_ frame: CGRect, in screen: CGRect) -> Bool {
        let requiredHeight = min(dragHeight, frame.height, screen.height)
        guard requiredHeight > 0 else { return false }
        let top = CGRect(x: screen.minX, y: frame.maxY - min(dragHeight, frame.height),
                         width: screen.width, height: min(dragHeight, frame.height))
        let intersection = top.intersection(screen)
        return !intersection.isNull
            && intersection.height + 0.5 >= requiredHeight
    }

    private static func preferredScreen(for frame: CGRect, in screens: [CGRect]) -> CGRect {
        screens.max { lhs, rhs in
            let lhsArea = overlapArea(frame, lhs)
            let rhsArea = overlapArea(frame, rhs)
            if lhsArea != rhsArea { return lhsArea < rhsArea }
            return distance(from: frame, to: lhs) > distance(from: frame, to: rhs)
        } ?? screens[0]
    }

    private static func overlapArea(_ frame: CGRect, _ screen: CGRect) -> CGFloat {
        let intersection = frame.intersection(screen)
        guard !intersection.isNull else { return 0 }
        return max(0, intersection.width) * max(0, intersection.height)
    }

    private static func distance(from frame: CGRect, to screen: CGRect) -> CGFloat {
        let dx = max(screen.minX - frame.maxX, frame.minX - screen.maxX, 0)
        let dy = max(screen.minY - frame.maxY, frame.minY - screen.maxY, 0)
        return hypot(dx, dy)
    }

    private static func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
        min(max(value, lower), max(lower, upper))
    }
}
