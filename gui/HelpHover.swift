import Combine
import CoreGraphics
import Foundation

/// 列表级帮助气泡的快照：文案 + 指针位置 + 帧盒代次 + 命中工具名。
struct HoverSnapshot: Equatable {
    var text: String?
    var point: CGPoint
    /// 产生这条快照时的帧盒代次；与当前代次不一致即视为过期（失效探针判据）。
    var generation: Int
    /// 命中的工具名；文案变化后按名字刷新或失效（F-02）。
    var name: String? = nil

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
    /// 文案或帧集失效通知（F-02）：气泡层订阅后把活动快照刷新到新文案或隐藏。
    let updates = PassthroughSubject<Void, Never>()

    /// 作废全部帧与文案，并推进代次。
    func reset() {
        generation &+= 1
        frames.removeAll()
        texts.removeAll()
        updates.send(())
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
            guard texts.removeValue(forKey: name) != nil else { return false }
            updates.send(())
            return true
        }
        if texts[name] == text { return false }
        texts[name] = text
        updates.send(())
        return true
    }

    /// 工具列表增删后只保留现有工具的帧与文案，防止已消失行继续命中旧几何（边界修复）。
    func retain(_ names: Set<String>) {
        let hadFrames = frames.count
        let hadTexts = texts.count
        frames = frames.filter { names.contains($0.key) }
        texts = texts.filter { names.contains($0.key) }
        if frames.count != hadFrames || texts.count != hadTexts {
            updates.send(())
        }
    }

    func hit(at point: CGPoint) -> HoverSnapshot? {
        for (name, frame) in frames where frame.contains(point) {
            return HoverSnapshot(text: texts[name] ?? "", point: point,
                                 generation: generation, name: name)
        }
        return nil
    }

    /// F-02：按当前文案与几何复核快照；文案改变时返回刷新后的快照，失效时返回 .none。
    func refreshed(_ snapshot: HoverSnapshot) -> HoverSnapshot {
        guard snapshot != .none, !snapshot.isEmpty,
              snapshot.generation == generation else { return .none }
        guard let name = snapshot.name else {
            return isValid(snapshot) ? snapshot : .none
        }
        guard let text = texts[name], !text.isEmpty,
              let frame = frames[name], frame.contains(snapshot.point) else { return .none }
        var next = snapshot
        next.text = text
        return next
    }

    /// 失效探针：这条快照是否仍属于当前帧盒且文案未被替换。
    /// false 表示上游已切换、列表已重置或帮助文案已变化，气泡必须刷新/消失。
    func isValid(_ snapshot: HoverSnapshot) -> Bool {
        guard !snapshot.isEmpty, snapshot.generation == generation else { return false }
        if let name = snapshot.name {
            guard texts[name] == snapshot.text,
                  let frame = frames[name],
                  frame.contains(snapshot.point) else { return false }
        }
        return true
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
