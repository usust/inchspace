import SwiftUI

struct PortManagerView: View {
    @State private var ports: [OccupiedPort] = []
    @State private var query = ""
    @State private var transport = "全部"
    @State private var busy = false
    @State private var message = ""
    @State private var pending: OccupiedPort?

    private var filtered: [OccupiedPort] {
        ports.filter { entry in
            let matchesTransport = transport == "全部" || entry.transport == transport
            let searchable = "\(entry.port) \(entry.process) \(entry.pid) \(entry.address) \(entry.transport)"
            return matchesTransport && (query.isEmpty || searchable.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                AppFeatureTitle("端口管理", subtitle: "本机 TCP 监听与 UDP 绑定")
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("刷新", systemImage: "arrow.clockwise", action: refresh)
                    .buttonStyle(.glass)
                    .disabled(busy)
            }
            .appFeatureHeaderBackground()
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    LocalToolSearchField(prompt: "搜索端口、进程、PID 或地址", text: $query)
                    Picker("协议", selection: $transport) {
                        ForEach(["全部", "TCP", "UDP"], id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                .padding(12)
                Divider()
                Table(filtered) {
                    TableColumn("端口") { Text($0.port).font(.body.monospaced().weight(.semibold)) }.width(min: 50, ideal: 70)
                    TableColumn("协议", value: \.transport).width(44)
                    TableColumn("进程", value: \.process)
                    TableColumn("PID") { Text(String($0.pid)).monospacedDigit() }.width(55)
                    TableColumn("监听地址", value: \.address)
                    TableColumn("操作") { entry in
                        Button("结束进程…", role: .destructive) { pending = entry }
                            .disabled(busy || entry.pid <= 1 || entry.pid == ProcessInfo.processInfo.processIdentifier)
                    }.width(84)
                }
                .scrollContentBackground(.hidden)
                .overlay {
                    if filtered.isEmpty && !busy {
                        ContentUnavailableView("没有匹配的端口", systemImage: "network", description: Text("刷新列表或修改筛选条件。"))
                    }
                }
                Divider()
                HStack {
                    Text("\(filtered.count) 个端口").fontWeight(.medium).monospacedDigit()
                    Spacer()
                    Text("仅显示当前用户可读取的进程")
                }
                .font(.caption).foregroundStyle(.secondary).padding(12)
            }
            .clipShape(.rect(cornerRadius: AppLayout.cardRadius))
            .appSurface()
            .padding(.horizontal, AppLayout.pagePadding)
            if !message.isEmpty {
                Text(message).textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, AppLayout.pagePadding).padding(.top, 8)
            }
            Color.clear.frame(height: AppLayout.pagePadding).accessibilityHidden(true)
        }
        .task { refresh() }
        .alert("结束占用端口的进程？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { entry in
            Button("取消", role: .cancel) { pending = nil }
            Button("结束进程", role: .destructive) { pending = nil; terminate(entry) }
        } message: { entry in
            Text("将向 \(entry.process)（PID \(entry.pid)）发送终止信号，以释放 \(entry.transport) 端口 \(entry.port)。该进程的其他服务也会停止，未保存的数据可能丢失。")
        }
    }

    private func refresh() {
        busy = true
        Task {
            do { ports = try await Task.detached { try PortService.load() }.value; message = "" }
            catch { message = error.localizedDescription }
            busy = false
        }
    }

    private func terminate(_ entry: OccupiedPort) {
        busy = true
        Task {
            do {
                try await Task.detached { try PortService.terminate(entry) }.value
                try await Task.sleep(for: .milliseconds(500))
                ports = try await Task.detached { try PortService.load() }.value
                message = ports.contains(where: { $0.pid == entry.pid }) ? "已发送终止信号，进程仍在运行；请稍后刷新。" : "已发送终止信号并刷新端口列表。"
            } catch { message = error.localizedDescription }
            busy = false
        }
    }
}
