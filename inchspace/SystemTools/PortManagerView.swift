import SwiftUI

private extension OccupiedPort {
    var numericPort: Int { Int(port) ?? 0 }
}

struct PortManagerView: WorkspacePage {
    @ObservedObject private var requested = PetPortSelection.shared
    @State private var ports: [OccupiedPort] = []
    @SceneStorage("ports.query") private var query = ""
    @SceneStorage("ports.transport") private var transport = "全部"
    @SceneSelection<String>("ports.selected") private var selection
    @StateObject private var batch = AppBatchOperation<Int32>()
    @SceneStorage("ports.pidFilter") private var pidFilter = 0
    @FocusState private var tableFocused: Bool
    @State private var loaded = false
    @SceneStorage("ports.inspector") private var showsInspector = false
    @SceneStorage("ports.columns") private var columns = TableColumnCustomization<OccupiedPort>()
    @State private var sortOrder = [KeyPathComparator(\OccupiedPort.numericPort)]
    @State private var busy = false
    @State private var message: String?
    @State private var severity: AppSeverity = .info
    @State private var pending: [PortProcessTarget] = []
    @State private var searchRequest = 0

    private var filtered: [OccupiedPort] {
        ports.filter { entry in
            let matchesTransport = transport == "全部" || entry.transport == transport
            let searchable = "\(entry.port) \(entry.process) \(entry.pid) \(entry.address) \(entry.transport)"
            return (pidFilter == 0 || Int(entry.pid) == pidFilter) && matchesTransport && (query.isEmpty || searchable.localizedCaseInsensitiveContains(query))
        }.sorted(using: sortOrder)
    }

    private var selectedPorts: [OccupiedPort] { filtered.filter { selection.contains($0.id) } }
    private var selectedPort: OccupiedPort? { selection.count == 1 ? selectedPorts.first : nil }
    private var processing: Bool { busy || batch.running }

    var pageContent: some View {
        content
        .appWindowToolbar(.portManager, subtitle: "本机 TCP 监听与 UDP 绑定") {
            if busy { ProgressView("正在更新端口列表").controlSize(.small) }
            Menu("端口操作", systemImage: "ellipsis.circle") {
                Button("查看进程详情") { showsInspector = true }
                actions(for: selectedPorts)
            }.help("查看进程详情或结束所选进程").accessibilityLabel("端口操作")
            Button("刷新", systemImage: "arrow.clockwise", action: refresh).appPrimaryToolbarAction().disabled(processing)
                .help(busy ? "正在更新端口列表" : "重新读取占用端口")
                .accessibilityLabel("刷新端口列表")
        }
        .appCommands {
            AppCommand("搜索端口", key: "f", modifiers: .command) { searchRequest += 1 }
            if !processing { AppCommand("刷新端口", key: "r", modifiers: .command, action: refresh) }
            AppCommand("进程检查器", key: "i", modifiers: [.command, .option]) { showsInspector.toggle() }
            if !selectedPorts.isEmpty, !processing {
                AppCommand("结束所选端口的 \(Set(selectedPorts.map(\.pid)).count) 个进程…") { requestTermination(selectedPorts) }
            }
        }
        .task { refresh() }
        .onChange(of: requested.port, initial: true) { _, port in
            guard let port else { return }
            requested.port = nil
            selection = []
            query = String(port)
            pidFilter = 0
            transport = "全部"
            if loaded { refresh() }
        }
        .confirmationDialog("结束 \(pending.count) 个进程？", isPresented: Binding(get: { !pending.isEmpty }, set: { if !$0 { pending = [] } }), titleVisibility: .visible, presenting: pending) { targets in
            Button("结束进程", role: .destructive) { terminate(targets) }
            Button("取消", role: .cancel) { }
        } message: { targets in
            let ports = targets.count == 1 ? "所选端口 \(targets[0].port.transport) \(targets[0].port.port)。" : ""
            Text(AppBatchConfirmation.message(names: targets.map(\.name), consequence: ports + "将发送终止信号。这些进程的所有服务都会停止，未保存的数据可能丢失。"))
        }
    }

    private var retryAction: (() -> Void)? {
        guard severity == .error else { return nil }
        return { refresh() }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if let message { AppBanner(message, severity: severity, retry: retryAction).padding(12) }
            HStack(spacing: 12) {
                LocalToolSearchField(prompt: "搜索端口、进程、PID 或地址", text: $query, focusRequest: searchRequest)
                Picker("协议", selection: $transport) {
                    ForEach(["全部", "TCP", "UDP"], id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu)
                Picker("进程", selection: $pidFilter) {
                    Text("全部进程").tag(0)
                    ForEach(PortProcessTarget.targets(for: ports, all: ports).sorted { $0.port.process < $1.port.process }) { item in
                        Text(item.name).tag(Int(item.id))
                    }
                }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 210)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            Divider()
            table
            Divider()
            AppBatchFeedback(operation: batch)
            if selection.isEmpty {
                HStack { Text("显示 \(filtered.count) / 共 \(ports.count)").monospacedDigit(); Spacer(); Text("当前用户可读取的进程") }
                    .font(.caption).foregroundStyle(.secondary).padding(12)
            } else {
                let rows = selectedPorts
                AppBatchBar(count: selection.count, unit: "个端口 · \(Set(rows.map(\.pid)).count) 个进程", clear: { selection.removeAll() }) {
                    ViewThatFits(in: .horizontal) {
                        HStack { actions(for: rows) }.fixedSize()
                        Menu("端口操作") { actions(for: rows) }
                    }
                }
            }
        }
        .appInspector(isPresented: $showsInspector, storageKey: "ports.inspectorWidth", selectionKey: selection) {
            AppInspector(selectedPort?.process ?? "进程详情") {
                if let port = selectedPort {
                    LabeledContent("进程 ID", value: String(port.pid)).monospacedDigit()
                    LabeledContent("协议", value: port.transport)
                    LabeledContent("监听端口", value: port.port).monospacedDigit()
                    Text(port.address).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                } else if selection.count > 1 { Text("已选 \(selection.count) 个端口，涉及 \(Set(selectedPorts.map(\.pid)).count) 个进程") } else { Text("选择一个端口查看进程信息。").foregroundStyle(.secondary) }
            }
        }
    }

    private var table: some View {
        Table(filtered, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("端口", value: \.numericPort) { Text($0.port).monospacedDigit().lineLimit(1).help($0.port) }.width(min: 44, ideal: 64).customizationID("port")
            TableColumn("协议", value: \.transport) { Text($0.transport).lineLimit(1).help($0.transport) }.width(min: 44, ideal: 64).customizationID("transport")
            TableColumn("进程", value: \.process) { Text($0.process).lineLimit(1).help($0.process) }.width(min: 85, ideal: 160).customizationID("process")
            TableColumn("PID", value: \.pid) { Text(String($0.pid)).monospacedDigit().lineLimit(1).help(String($0.pid)) }.width(min: 48, ideal: 72).customizationID("pid")
            TableColumn("监听地址", value: \.address) { Text($0.address).lineLimit(1).help($0.address) }.width(min: 85, ideal: 160).customizationID("address")
        }
        .appTable()
        .accessibilityLabel("本机端口")
        .focused($tableFocused)
        .appSelection($selection, visible: filtered.map(\.id), ready: loaded)
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.isEmpty { Button("全选可见端口") { selection = Set(filtered.map(\.id)) }; Button("刷新", action: refresh) }
            else { Button("查看进程详情") { selection = ids; showsInspector = true }; actions(for: filtered.filter { ids.contains($0.id) }) }
        } primaryAction: { ids in selection = ids; showsInspector = !ids.isEmpty }
        .onDeleteCommand { requestTermination(selectedPorts) }
        .overlay {
            if filtered.isEmpty && !busy {
                if query.isEmpty && transport == "全部" && pidFilter == 0 {
                    AppEmptyState("暂无端口", symbol: "network", description: "重新读取本机可见的进程。", actionTitle: "刷新", action: refresh)
                } else {
                    AppEmptyState("没有匹配的端口", symbol: "magnifyingglass", description: "更改关键词或协议筛选。", actionTitle: "清除筛选") { query = ""; transport = "全部"; pidFilter = 0 }
                }
            }
        }
    }

    @ViewBuilder private func actions(for rows: [OccupiedPort]) -> some View {
        let targets = PortProcessTarget.targets(for: rows, all: ports)
        Button(targets.count == 1 ? "结束该进程的全部端口…" : "结束 \(targets.count) 个进程…", role: .destructive) { requestTermination(rows) }
            .disabled(rows.isEmpty || processing)
        Menu("复制") {
            AppCopyButton("复制端口", text: { Array(Set(rows.map(\.numericPort))).sorted().map(String.init).joined(separator: "\n") })
            AppCopyButton("复制 PID", text: { targets.map { String($0.id) }.joined(separator: "\n") })
            AppCopyButton("复制 lsof 命令", text: { Set(rows.map(\.numericPort)).sorted().map { "lsof -i :\($0)" }.joined(separator: "\n") })
        }.disabled(rows.isEmpty)
    }

    private func requestTermination(_ rows: [OccupiedPort]) {
        guard !processing, !rows.isEmpty else { return }
        pending = PortProcessTarget.targets(for: rows, all: ports)
    }

    private func refresh() { refresh(afterSignalling: []) }

    private func refresh(afterSignalling pids: Set<Int32>) {
        guard !processing else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if !pids.isEmpty { try await Task.sleep(for: .milliseconds(500)) }
                ports = try await Task.detached { try PortService.load() }.value
                loaded = true
                if !ports.contains(where: { Int($0.pid) == pidFilter }) { pidFilter = 0 }
                let remaining = Set(ports.map(\.pid)).intersection(pids)
                severity = remaining.isEmpty ? .info : .warning
                message = remaining.isEmpty ? nil : "已发送终止信号，仍有 \(remaining.count) 个进程占用端口。可稍后刷新。"
            } catch {
                severity = .error
                message = error.localizedDescription
            }
        }
    }

    private func terminate(_ targets: [PortProcessTarget]) {
        let byPID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.port) })
        batch.run(ids: targets.map(\.id), title: "发送终止信号", operation: { pid in
            guard let entry = byPID[pid] else { return }
            do { try await Task.detached { try PortService.terminate(entry) }.value }
            catch { throw SystemToolError(message: "\(entry.process)（PID \(pid)）· \(error.localizedDescription)") }
        }, completion: { succeeded in
            selection.subtract(ports.filter { succeeded.contains($0.pid) }.map(\.id))
            tableFocused = true
            refresh(afterSignalling: succeeded)
        })
    }
}
