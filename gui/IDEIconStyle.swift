import CoreGraphics

/// 下游 IDE 图标的显示尺寸。
///
/// trim 素材已经按实际不透明边界裁切。图标几何只在 `visualSize(key:slot:)`
/// 一个入口换算：布局槽位（slot）永远不变，绘制边长由它推导，
/// 超出槽位的部分向两侧对称溢出，不撑高行高。
enum IDEIconStyle {
    /// 方形图标（已裁边素材）在 28pt 槽位下的绘制边长。28pt 时与上游 MCP 图标
    /// 同列对比偏小（2026-12-07 用户反馈「Trae 比 MCP 小」），统一画到 32pt。
    static let squareDisplaySize: CGFloat = 32

    /// 视觉尺寸补偿：各品牌图标内部留白不同。实测深色版图形占方块的比例——
    /// WorkBuddy 0.96、MiniMax 0.74，所以 MiniMax 放大 1.25 后两者看起来一样大。
    /// 图标本身的颜色、材质一律不改。只做渲染层放大，不改布局槽位，避免撑高侧栏行。
    static func opticalScale(for key: String) -> CGFloat {
        switch key {
        case "minimax": return 1.25
        default: return squareDisplaySize / 28
        }
    }

    /// 唯一几何入口：给定布局槽位边长，返回实际绘制边长。
    /// 调用方按目标尺寸直接渲染位图（不再画 28pt 再 scaleEffect 放大），避免位图插值发虚。
    static func visualSize(key: String, slot: CGFloat) -> CGFloat {
        slot * opticalScale(for: key)
    }
}
