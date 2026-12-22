import Foundation

/// 运行期诊断开关（默认关闭，零成本）。
///
/// 只由环境变量启用：`AIO_DIAG=1`，输出追加到 `AIO_DIAG_PATH`（默认 /tmp/aio-diag.log）。
/// 用途：
///   ① 记录 onAppear / onDisappear 与定时器、滚动监听的启停，核对「快照动画或关窗重开之后
///      定时器是否还会重新启动」（AC-2）。
///   ② 记录主窗口数量与打开时的几何钳制结果（AC-3 / AC-4）。
///   ③ 汇总高频重算计数（整卡 body 次数 vs 气泡层 body 次数），量化悬停隔离（AC-7）。
///
/// 正常启动时 `enabled == false`，所有调用第一行就返回，不影响界面、不产生 IO。
enum RuntimeDiag {
    static let enabled = ProcessInfo.processInfo.environment["AIO_DIAG"] == "1"
    static let path = ProcessInfo.processInfo.environment["AIO_DIAG_PATH"] ?? "/tmp/aio-diag.log"

    private static let lock = NSLock()
    private static var counters: [String: Int] = [:]
    private static var started = false

    /// 进程启动时调用一次：清空日志、起一个 2 秒的计数快照，退出时补一帧终值。
    static func start() {
        guard enabled, !started else { return }
        started = true
        FileManager.default.createFile(atPath: path, contents: nil)
        FileHandle(forWritingAtPath: path)?.closeFile()
        log("session start pid=\(ProcessInfo.processInfo.processIdentifier)")
        let timer = Timer(timeInterval: 2, repeats: true) { _ in flush("tick") }
        RunLoop.main.add(timer, forMode: .common)
        atexit { RuntimeDiag.flush("exit") }
    }

    /// 追加一行事件日志（带秒级时间戳）。
    static func log(_ message: String) {
        guard enabled else { return }
        lock.lock()
        appendLocked("\(stamp()) \(message)\n")
        lock.unlock()
    }

    /// 累加一个计数键。
    static func count(_ key: String) {
        guard enabled else { return }
        lock.lock()
        counters[key, default: 0] += 1
        lock.unlock()
    }

    /// 把当前计数快照落盘。
    static func flush(_ tag: String) {
        guard enabled else { return }
        lock.lock()
        let body = counters.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        appendLocked("\(stamp()) counters[\(tag)] \(body)\n")
        lock.unlock()
    }

    private static func stamp() -> String {
        String(format: "%.3f", Date().timeIntervalSince1970)
    }

    private static func appendLocked(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        if let fh = FileHandle(forWritingAtPath: path) {
            defer { try? fh.close() }
            fh.seekToEndOfFile()
            fh.write(data)
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}
