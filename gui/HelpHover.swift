import Combine
import CoreGraphics
import Foundation

/// 列表级帮助气泡的快照：文案 + 指针位置 + 帧盒代次。
struct HoverSnapshot: Equatable {
    var text: String?
    var point: CGPoint
    /// 产生这条快照时的帧盒代次；与当前代次不一致即视为过期（失效探针判据）。
    var generation: Int

    static let none = HoverSnapshot(text: nil, point: .zero, generation: -1)

    var isEmpty: Bool { (text?.isEmpty ?? true) }
}

/// 帮助文案与几何帧的引用盒（写入不触发视图更新）。
///
/// 代次（generation）是过期失效判据：上游切换、列表重置时 `reset()` 递增代次并清空帧，
/// 因此上一个上游登记的帧与文案不可能再命中，旧快照也不会被贴到新上游的行上。
final class HelpFrameBox {
    private var frames: [String: CGRect] = [:]
    private var texts: [String: String] = [:]
    private(set) var generation: Int = 0

    /// 作废全部帧与文案，并推进代次。
    func reset() {
        generation &+= 1
        frames.removeAll()
        texts.removeAll()
    }

    func setFrame(_ rect: CGRect, for name: String) {
        frames[name] = rect
    }

    func frame(for name: String) -> CGRect {
        frames[name] ?? .zero
    }

    /// 只在文案真的变化时才写入，返回值表示是否发生变化。
    @discardableResult
    func setText(_ text: String, for name: String) -> Bool {
        if text.isEmpty {
            return texts.removeValue(forKey: name) != nil
        }
        if texts[name] == text { return false }
        texts[name] = text
        return true
    }

    func hit(at point: CGPoint) -> HoverSnapshot? {
        for (name, frame) in frames where frame.contains(point) {
            return HoverSnapshot(text: texts[name] ?? "", point: point, generation: generation)
        }
        return nil
    }

    /// 失效探针：这条快照是否仍属于当前帧盒。
    /// false 表示上游已切换或列表已重置，气泡必须立刻消失，不得显示旧上游文案。
    func isValid(_ snapshot: HoverSnapshot) -> Bool {
        !snapshot.isEmpty && snapshot.generation == generation
    }
}

/// 悬停状态通道。
///
/// 用 PassthroughSubject 而不是 ObservableObject：持有者（工具整卡）不订阅它，
/// 因此写入悬停状态不会让整卡 body 重算；只有气泡层用 onReceive 更新自己的 @State，
/// 一次悬停只失效气泡层本身。
final class HelpHoverRelay {
    let changes = PassthroughSubject<HoverSnapshot, Never>()
    private(set) var latest: HoverSnapshot = .none

    func show(_ snapshot: HoverSnapshot) {
        guard snapshot != latest else { return }
        latest = snapshot
        RuntimeDiag.count("hover_event")
        changes.send(snapshot)
    }

    func clear() {
        guard latest != .none else { return }
        latest = .none
        changes.send(.none)
    }
}
