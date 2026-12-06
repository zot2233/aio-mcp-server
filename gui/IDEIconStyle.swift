import CoreGraphics

/// 下游 IDE 图标的显示尺寸。
///
/// trim 素材已经按实际不透明边界裁切，底板尺寸基本一致。此前按品牌放大整图
/// 会连白底/底板一起放大，导致侧栏图标外框不齐，因此统一使用 1:1 外框。
enum IDEIconStyle {
    /// 保留 key 参数供调用方与测试使用；未知 key 同样返回 1。
    static func scale(for key: String) -> CGFloat {
        _ = key
        return 1.0
    }

    /// 宽高相等；调用方应在原有基础尺寸的布局容器内居中，避免影响行高。
    static func displayedSize(key: String, baseSize: CGFloat) -> CGSize {
        let size = baseSize * scale(for: key)
        return CGSize(width: size, height: size)
    }
}
