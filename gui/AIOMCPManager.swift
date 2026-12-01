import SwiftUI
import AppKit
import Darwin

// MARK: - Model

struct UpstreamInfo: Identifiable, Decodable {
    let name: String
    let enabled: Bool
    let ready: Bool
    let tools: Int
    let mode: String
    let max_concurrency: Int
    let timeout_sec: Double
    let priority: Int
    let qlen: Int
    let active: Int
    let transport: String
    var id: String { name }
}

struct OAuthState: Decodable {
    let provider: String
    let state: String
    let expires_at: Double?
    let seconds_left: Int?
    let has_refresh_token: Bool
}

struct HubStatus: Decodable {
    let pid: Int
    let socket: String
    let http: String?
    let upstreams: [UpstreamInfo]
    let oauth: [String: OAuthState]
    let tools_total: Int
}

struct ToolItem: Decodable, Identifiable {
    let name: String
    let description: String
    var id: String { name }
}

// MARK: - Hub client (Unix domain socket, same user, no token)

final class HubClient: ObservableObject {
    @Published var connected = false
    @Published var lastError: String?

    private let sockPath: String
    private let queue = DispatchQueue(label: "aio.mcp.gui.client")
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var buffer = Data()
    private var pending: [Int: ([String: Any]) -> Void] = [:]
    private var nextId = 1

    init(sockPath: String = ProcessInfo.processInfo.environment["AIO_MCP_SOCK"]
         ?? (("~/.config/aisandbox/aio-mcp/server.sock") as NSString).expandingTildeInPath) {
        self.sockPath = sockPath
        connect()
    }

    func connect() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd >= 0 { close(self.fd) }
            let s = socket(AF_UNIX, SOCK_STREAM, 0)
            if s < 0 {
                DispatchQueue.main.async { self.lastError = "socket failed" }
                return
            }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(self.sockPath.utf8)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 104) { dst in
                    for i in 0..<min(pathBytes.count, 103) { dst[i] = CChar(bitPattern: pathBytes[i]) }
                    dst[min(pathBytes.count, 103)] = 0
                }
            }
            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(s, $0, len)
                }
            }
            if rc != 0 {
                close(s)
                DispatchQueue.main.async {
                    self.connected = false
                    self.lastError = "中枢未运行或 socket 不可达"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connect() }
                }
                return
            }
            self.fd = s
            DispatchQueue.main.async {
                self.connected = true
                self.lastError = nil
            }
            Thread.detachNewThread { [weak self] in self?.readLoop() }
        }
    }

    private func readLoop() {
        var buf = [UInt8](repeating: 0, count: 65536)
        while fd >= 0 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            buffer.append(contentsOf: buf[0..<n])
            drain()
        }
        let old = fd
        fd = -1
        if old >= 0 { close(old) }
        DispatchQueue.main.async {
            self.connected = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connect() }
        }
    }

    private func drain() {
        while let idx = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<idx)
            buffer.removeSubrange(buffer.startIndex...idx)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            if let id = obj["id"] as? Int {
                lock.lock()
                let cb = pending.removeValue(forKey: id)
                lock.unlock()
                if let cb { DispatchQueue.main.async { cb(obj) } }
            }
        }
    }

    func call(_ method: String, _ params: [String: Any] = [:],
              completion: @escaping ([String: Any]) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.fd < 0 {
                DispatchQueue.main.async { completion(["error": ["message": "未连接中枢"]]) }
                return
            }
            let id = self.nextId
            self.nextId += 1
            let req: [String: Any] = ["jsonrpc": "2.0", "id": id,
                                      "method": method, "params": params]
            guard let data = try? JSONSerialization.data(withJSONObject: req) else { return }
            var payload = data
            payload.append(0x0A)
            self.lock.lock()
            self.pending[id] = completion
            self.lock.unlock()
            payload.withUnsafeBytes { raw in
                _ = write(self.fd, raw.baseAddress, raw.count)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cb = self.pending.removeValue(forKey: id)
                self.lock.unlock()
                if let cb { DispatchQueue.main.async { cb(["error": ["message": "请求超时"]]) } }
            }
        }
    }
}

// MARK: - Root view

struct ContentView: View {
    @StateObject private var client = HubClient()
    @State private var status: HubStatus?
    @State private var groups: [String: [ToolItem]] = [:]
    @State private var selected: String?
    @State private var showLogs = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .background(backdrop)
        .frame(minWidth: 900, minHeight: 580)
        .onAppear {
            refresh()
            Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in refresh() }
        }
        .sheet(isPresented: $showLogs) { LogSheet(client: client) }
    }

    private var backdrop: some View {
        LinearGradient(colors: [Color(red: 0.06, green: 0.08, blue: 0.13),
                                Color(red: 0.10, green: 0.07, blue: 0.16)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
        .ignoresSafeArea()
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up")
                Text("All-in-One MCP").font(.headline)
            }
            .padding(.top, 8)

            HStack(spacing: 6) {
                Circle().fill(client.connected ? Color.green : Color.red).frame(width: 8, height: 8)
                Text(client.connected ? "已连接" : "未连接")
                    .font(.caption).foregroundStyle(.secondary)
            }

            List(selection: $selected) {
                ForEach(status?.upstreams ?? []) { up in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(up.enabled ? (up.ready ? Color.green : Color.orange) : Color.gray)
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(up.name).font(.system(size: 13, weight: .medium))
                            Text("\(up.tools) 工具 · \(up.mode)")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if up.qlen + up.active > 0 {
                            Text("\(up.qlen + up.active)")
                                .font(.caption2)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .glassEffect(.regular, in: .capsule)
                        }
                    }
                    .tag(up.name)
                }
            }
            .scrollContentBackground(.hidden)

            Button {
                showLogs = true
            } label: {
                Label("日志", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)

            Button {
                refresh()
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
        }
        .padding(12)
        .background(.ultraThinMaterial)
        .navigationSplitViewColumnWidth(min: 220, ideal: 240)
    }

    @ViewBuilder
    private var detail: some View {
        if let name = selected,
           let up = status?.upstreams.first(where: { $0.name == name }) {
            UpstreamDetail(client: client, up: up, oauth: status?.oauth[name],
                           tools: groups[name] ?? [], socket: status?.socket ?? "",
                           http: status?.http, onChanged: refresh)
                .padding(20)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "wand.and.stars").font(.system(size: 44))
                Text("All-in-One MCP").font(.largeTitle.bold())
                Text("One MCP server for all your MCP servers")
                    .foregroundStyle(.secondary)
                if let s = status {
                    Text("\(s.upstreams.count) 个上游 · \(s.tools_total) 个工具")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassEffect(.regular, in: .rect(cornerRadius: 28))
            .padding(40)
        }
    }

    private func refresh() {
        client.call("admin/status") { resp in
            guard let result = resp["result"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: result),
                  let decoded = try? JSONDecoder().decode(HubStatus.self, from: data)
            else { return }
            status = decoded
            if selected == nil { selected = decoded.upstreams.first?.name }
        }
        client.call("admin/tools") { resp in
            guard let result = resp["result"] as? [String: Any],
                  let raw = result["groups"] as? [String: [[String: Any]]]
            else { return }
            var out: [String: [ToolItem]] = [:]
            for (k, arr) in raw {
                out[k] = arr.compactMap { d in
                    guard let n = d["name"] as? String else { return nil }
                    return ToolItem(name: n, description: d["description"] as? String ?? "")
                }
            }
            groups = out
        }
    }
}

// MARK: - Detail

struct UpstreamDetail: View {
    let client: HubClient
    let up: UpstreamInfo
    let oauth: OAuthState?
    let tools: [ToolItem]
    let socket: String
    let http: String?
    let onChanged: () -> Void

    @State private var mode: String = "fifo"
    @State private var concurrency: Int = 1
    @State private var timeout: String = "60"
    @State private var priority: String = "100"
    @State private var copied = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                controls
                if let oauth { oauthCard(oauth) }
                toolsCard
            }
            .padding(.bottom, 24)
        }
        .onAppear(perform: sync)
        .onChange(of: up.name) { _, _ in sync() }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text(up.name).font(.system(size: 26, weight: .semibold))
                HStack(spacing: 10) {
                    Label(up.ready ? "运行中" : (up.enabled ? "启动中" : "已停用"),
                          systemImage: "circle.fill")
                        .font(.caption)
                        .foregroundStyle(up.ready ? .green : (up.enabled ? .orange : .gray))
                    Text("\(up.transport) · \(up.tools) 工具").font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("启用", isOn: Binding(
                get: { up.enabled },
                set: { v in
                    client.call("admin/set_enabled", ["upstream": up.name, "enabled": v]) { _ in
                        onChanged()
                    }
                }))
            .toggleStyle(.switch)
            .labelsHidden()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("排队策略").font(.headline)
            Picker("模式", selection: $mode) {
                Text("off 直通").tag("off")
                Text("fifo 串行").tag("fifo")
                Text("limit 限流").tag("limit")
            }
            .pickerStyle(.segmented)

            HStack(spacing: 18) {
                Stepper(value: $concurrency, in: 1...8) {
                    Text("最大并发 \(concurrency)")
                }
                .disabled(mode != "limit")
                TextField("超时秒", text: $timeout).frame(width: 90)
                TextField("优先级", text: $priority).frame(width: 90)
                Spacer()
                Button("应用") {
                    let q: [String: Any] = [
                        "mode": mode,
                        "max_concurrency": concurrency,
                        "timeout_sec": Double(timeout) ?? 60,
                        "priority": Int(priority) ?? 100,
                    ]
                    client.call("admin/set_queue", ["upstream": up.name, "queue": q]) { _ in
                        onChanged()
                    }
                }
                .buttonStyle(.glassProminent)
            }
            .font(.callout)

            Text("当前：\(up.mode)，并发上限 \(up.max_concurrency)，排队 \(up.qlen)，执行中 \(up.active)")
                .font(.caption).foregroundStyle(.secondary)

            Divider().opacity(0.3)

            HStack(spacing: 10) {
                Button {
                    copy(socket, tag: "socket")
                } label: {
                    Label("复制 socket", systemImage: "doc.on.doc")
                }
                .buttonStyle(.glass)

                if let http {
                    Button {
                        copy(http, tag: "http")
                    } label: {
                        Label("复制 HTTP 地址", systemImage: "link")
                    }
                    .buttonStyle(.glass)
                    Button {
                        client.call("admin/http_token_copy") { resp in
                            if let r = resp["result"] as? [String: Any],
                               let t = r["token"] as? String {
                                copy(t, tag: "token", silent: true)
                            }
                        }
                    } label: {
                        Label("复制令牌", systemImage: "key")
                    }
                    .buttonStyle(.glass)
                }
                Spacer()
                Text(copied).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private func oauthCard(_ o: OAuthState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("授权").font(.headline)
                Spacer()
                Text(label(o.state))
                    .font(.caption)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .glassEffect(.regular.tint(tint(o.state)), in: .capsule)
            }
            if let left = o.seconds_left {
                Text("令牌有效期：\(left / 3600) 小时 \(left % 3600 / 60) 分")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button("授权 / 重新授权") {
                    client.call("admin/oauth_begin", ["provider": o.provider]) { resp in
                        if let r = resp["result"] as? [String: Any],
                           let u = r["authorize_url"] as? String,
                           let url = URL(string: u) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                .buttonStyle(.glassProminent)
                Button("撤销") {
                    client.call("admin/oauth_revoke", ["provider": o.provider]) { _ in onChanged() }
                }
                .buttonStyle(.glass)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private var toolsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("工具（\(tools.count)）").font(.headline)
            ForEach(tools) { t in
                VStack(alignment: .leading, spacing: 3) {
                    Text(t.name).font(.system(size: 13, weight: .medium, design: .monospaced))
                    if !t.description.isEmpty {
                        Text(t.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .glassEffect(.regular, in: .rect(cornerRadius: 12))
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private func label(_ s: String) -> String {
        switch s {
        case "authorized": return "已授权"
        case "expiring": return "将过期"
        case "needs_reauth": return "需重授权"
        default: return "未授权"
        }
    }

    private func tint(_ s: String) -> Color {
        switch s {
        case "authorized": return .green
        case "expiring": return .orange
        case "needs_reauth": return .red
        default: return .gray
        }
    }

    private func sync() {
        mode = up.mode
        concurrency = max(1, up.max_concurrency)
        timeout = String(Int(up.timeout_sec))
        priority = String(up.priority)
    }

    private func copy(_ value: String, tag: String, silent: Bool = false) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = silent ? "令牌已复制" : "已复制 \(tag)"
    }
}

// MARK: - Logs

struct LogSheet: View {
    let client: HubClient
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("运行日志").font(.headline)
                Spacer()
                Button("刷新") { load() }.buttonStyle(.glass)
                Button("关闭") { dismiss() }.buttonStyle(.glass)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
        }
        .padding(18)
        .frame(width: 760, height: 520)
        .background(.ultraThinMaterial)
        .onAppear(perform: load)
    }

    private func load() {
        client.call("admin/logs", ["lines": 300]) { resp in
            if let r = resp["result"] as? [String: Any],
               let l = r["lines"] as? [String] {
                lines = l
            }
        }
    }
}
