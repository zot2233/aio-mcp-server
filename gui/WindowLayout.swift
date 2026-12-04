import CoreGraphics

/// 窗口平铺识别的纯几何规则。
///
/// macOS 没有公开的“当前是否半屏平铺”只读属性；这里用窗口 frame 与屏幕可见区域
/// 的接近程度识别左/右半屏和接近整屏的平铺。它是状态转变判据，不是系统私有 API。
enum WindowLayout {
    static let minimumContentSize = CGSize(width: 1100, height: 760)
    static let tolerance: CGFloat = 28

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
}
