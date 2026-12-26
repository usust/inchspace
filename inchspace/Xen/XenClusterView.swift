import SwiftUI

struct XenClusterView: View {
    @ObservedObject var store: XenStore
    let cluster: XenCluster
    let addServers: ([XenServerDraft]) -> Void
    let back: () -> Void
    @State private var section: XenResourceKind = .pool
    @State private var query = ""
    @State private var selected: XenRecord?
    @State private var resourceHistory: [XenRecord] = []
    @State private var editingConnection = false
    @State private var removing = false
    @State private var showsTasks = false
    @State private var showsNetworkEditor = false
    @State private var showsAlerts = false
    @State private var showsVMWizard = false
    @State private var showsStartDelays = false
    @SceneSelection<String> private var selectedIDs: Set<String>
    @State private var compactInspector = false
    @StateObject private var batch = AppBatchOperation<String>()
    @State private var sortOrder = [KeyPathComparator(\XenRecord.name)]
    @State private var guestMetrics: [String: XenValue] = [:]
    @State private var guestMetricsRevision = 0
    @State private var unavailableReason: String?
    @State private var batchRequest: BatchRequest?
    private struct BatchRequest { let action: XenPowerAction; let targets: [XenRecord]; let pool: String? }

    init(store: XenStore, cluster: XenCluster, initialSection: XenResourceKind = .pool,
         addServers: @escaping ([XenServerDraft]) -> Void, back: @escaping () -> Void) {
        self.store = store; self.cluster = cluster; self.back = back
        self.addServers = addServers
        _section = State(initialValue: initialSection)
        _selectedIDs = SceneSelection("xen.\(cluster.id).resources")
    }
    private var state: XenConnectionState { store.state(cluster.id) }
    private var records: [XenRecord] {
        (state.records[section] ?? []).filter { query.isEmpty || $0.name.localizedStandardContains(query) || $0.uuid.localizedStandardContains(query) }.sorted(using: sortOrder)
    }
    private var selectedRecords: [XenRecord] {
        let ids = selectedIDs
        return records.filter { ids.contains($0.id) }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("返回服务器", systemImage: "chevron.left", action: back).labelStyle(.iconOnly).help("返回服务器列表")
                VStack(alignment: .leading, spacing: 4) {
                    Text(cluster.name).font(AppTokens.sectionTitle).lineLimit(1).truncationMode(.middle).help(cluster.name)
                    Text("Xen 集群 · \(cluster.address)").font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(cluster.address)
                }
                Spacer()
                toolbarActions
            }.padding(.horizontal, AppTokens.cardPadding).padding(.vertical, AppTokens.inlineGap)
            Divider()
            if let message = unavailableReason ?? store.error {
                HStack {
                    AppBanner(message, severity: unavailableReason == nil ? .error : .warning)
                    Button("关闭提示", systemImage: "xmark") { unavailableReason = nil; store.error = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("关闭提示")
                }.padding(8)
            }
            if state.connected {
                HStack(spacing: 0) {
                    navigation.frame(width: 160)
                    Divider()
                    Group { if section == .pool { overview } else { resourceList } }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else { connectionState }
            activityBar
        }
        .appInspector(isPresented: Binding(get: { (selected != nil || selectedIDs.count > 1) && state.connected }, set: { if !$0 { selected = nil; selectedIDs = []; resourceHistory = []; compactInspector = false } }), storageKey: "xen.inspectorWidth", selectionKey: selectedIDs, width: 440, presentsInCompactWidth: compactInspector) {
            if selectedIDs.count > 1 {
                let targets = selectedRecords
                Form {
                    Section("已选 \(targets.count) 项\(section.title)") {
                        let groups = Dictionary(grouping: targets, by: { section == .vm ? $0.stateTitle : resourceStatus($0) })
                        ForEach(groups.keys.sorted(), id: \.self) { state in LabeledContent(state, value: "\(groups[state]?.count ?? 0)") }
                    }
                }.formStyle(.grouped)
            } else if let selected {
                XenResourceDetail(store: store, cluster: cluster, record: selected, back: {
                    self.selected = resourceHistory.popLast()
                    if self.selected == nil { selectedIDs.removeAll() }
                }, saveAsServer: { saveAsServers([selected]) }, openResource: { resource in
                    resourceHistory.append(selected)
                    self.selected = resource
                }).id(selected.id)
            }
        }
        .navigationTitle(cluster.name)
        .appCommands {
            AppCommand("返回服务器列表", action: back)
            if state.connected && !refreshing {
                AppCommand("刷新\(cluster.name)的\(section.title)", key: "r", action: refreshCurrentSection)
            }
        }
        .confirmationDialog(batchRequest.map { "\($0.action.title) \($0.targets.count) 台虚拟机？" } ?? "虚拟机操作", isPresented: Binding(get: { batchRequest != nil }, set: { if !$0 { batchRequest = nil } }), titleVisibility: .visible, presenting: batchRequest) { request in
            Button(request.action.title, role: request.action == .start ? nil : .destructive) { execute(request) }
        } message: { request in
            Text(AppBatchConfirmation.message(names: request.targets.map(\.name), consequence: "将逐台校验状态并执行\(request.action.title)。如执行结果未知，将暂停后续操作以供核对。"))
        }
        .sheet(isPresented: $showsStartDelays) { XenStartDelayEditor(store: store, cluster: cluster) }
        .sheet(isPresented: $showsVMWizard) { XenVMWizard(store: store, cluster: cluster) }
        .sheet(isPresented: $showsAlerts) { XenAlertsView(center: store.alerts) }
        .sheet(isPresented: $showsNetworkEditor) { XenNetworkEditor(store: store, cluster: cluster) }
        .sheet(isPresented: $editingConnection) {
            XenClusterEditor(store: store, cluster: cluster) { _ in }
        }
        .confirmationDialog("移除“\(cluster.name)”？", isPresented: $removing) {
            Button("移除集群", role: .destructive) {
                Task { await store.remove(cluster.id); if !store.clusters.contains(where: { $0.id == cluster.id }) { back() } }
            }
        } message: { Text("仅移除本机连接配置和保存的密码，不修改远端资源。") }
        .task {
            if state.connected && section != .pool { await store.refresh(cluster.id, kind: section) }
        }
        .task(id: state.connected && section == .vm ? guestMetricsRevision : nil) {
            guestMetrics = [:]
            guard state.connected, section == .vm else { return }
            let metrics = try? await store.relatedRecords(cluster.id, api: "VM_guest_metrics")
            if !Task.isCancelled { guestMetrics = metrics ?? [:] }
        }
        .onChange(of: section) { _, kind in
            unavailableReason = nil
            selected = nil
            resourceHistory = []
            selectedIDs = []
            Task { await store.refresh(cluster.id, kind: kind) }
        }
        .onChange(of: selectedIDs) { _, ids in
            resourceHistory = []
            selected = ids.count == 1 ? records.first { ids.contains($0.id) } : nil
            if ids.isEmpty { compactInspector = false }
        }

        .onChange(of: state.records) { _, records in
            if let selected, let refreshed = records[selected.kind] {
                self.selected = refreshed.first { $0.id == selected.id }
            }
        }
    }
    private var refreshKinds: [XenResourceKind] { section == .pool ? [.pool, .host, .vm, .storage] : [section] }
    private var refreshing: Bool { refreshKinds.contains(where: state.loading.contains) }

    private func refreshCurrentSection() {
        guard state.connected, !refreshing else { return }
        if section == .vm { guestMetricsRevision += 1 }
        let kinds = refreshKinds
        Task {
            for kind in kinds {
                guard state.connected else { return }
                await store.refresh(cluster.id, kind: kind)
            }
        }
    }

    @ViewBuilder
    private var toolbarActions: some View {
        if refreshing { ProgressView().controlSize(.small) }
        if state.connected {
            Button(action: refreshCurrentSection) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.bordered).accessibilityLabel("刷新当前栏目").help("刷新当前栏目（⌘R）").disabled(refreshing)
        }
        Menu {
            if state.connected {
                Button("告警与规则…", systemImage: "bell.badge") { showsAlerts = true }
                Divider()
                Button("断开连接") {
                    if store.hasActiveOperation(cluster.id) { unavailableReason = "请等待集群操作完成后再断开连接。" }
                    else { Task { await store.disconnect(cluster.id) } }
                }
            } else {
                Button("编辑连接…") { editingConnection = true }.disabled(state.connecting)
            }
            Divider()
            Button("移除集群…", role: .destructive) {
                if store.hasActiveOperation(cluster.id) || state.connecting { unavailableReason = "请等待连接或集群操作完成后再移除。" }
                else { removing = true }
            }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.button).buttonStyle(.bordered).accessibilityLabel("集群操作").help("集群操作")
    }
    private var navigation: some View {
        List(selection: $section) {
            Section("资源清单") {
                ForEach(XenResourceKind.primary) { kind in Label(kind.title, systemImage: kind.symbol).tag(kind) }
            }
            Section("更多资源") {
                ForEach(XenResourceKind.additional) { kind in Label(kind.title, systemImage: kind.symbol).tag(kind) }
            }
        }.listStyle(.inset).accessibilityLabel("集群资源类别")
    }

    private var connectionState: some View {
        ContentUnavailableView {
            Label(state.connecting ? "正在连接集群" : "连接 Xen 集群", systemImage: "square.stack.3d.up")
        } description: {
            Text(state.connectionError ?? "连接后查看资源池、主机与虚拟机。")
        } actions: {
            if state.connecting { ProgressView().controlSize(.small) }
            else {
                Button("连接", systemImage: "bolt") { Task { await store.connect(cluster) } }
                    .buttonStyle(.borderedProminent)
                Button("编辑连接…") { editingConnection = true }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let error = state.errors[.pool] { AppBanner(error, severity: .error) }
                HStack(spacing: 12) {
                    summary(.host)
                    summary(.vm)
                    summary(.storage)
                }
                if let pool = state.records[.pool]?.first {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(pool.name).font(.headline)
                        if !pool["name_description"].string.isEmpty { Text(pool["name_description"].string).foregroundStyle(.secondary) }
                        LabeledContent("资源池 UUID", value: pool.uuid).textSelection(.enabled)
                        LabeledContent("高可用", value: pool.fields["ha_enabled"] == nil ? "未知" : pool["ha_enabled"].boolean ? "已启用" : "未启用")
                    }
                    .font(.callout)
                    .padding(20).appSurface()
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("主机").font(.headline)
                    if let error = state.errors[.host] { AppBanner(error, severity: .error) }
                    ForEach(state.records[.host] ?? []) { host in
                        Button { resourceHistory = []; selected = host; compactInspector = true } label: {
                            HStack {
                                Label(host.name, systemImage: "server.rack")
                                Spacer()
                                Text(host["address"].string).foregroundStyle(.secondary)
                                Text(host["enabled"].boolean ? "已启用" : "已禁用").foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption)
                            }
                            .font(.callout).padding(.vertical, 8).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                HStack {
                    Text("更新于").foregroundStyle(.secondary)
                    if let date = state.updatedAt { Text(date, style: .time).foregroundStyle(.secondary) }
                    Spacer()
                    Button("虚拟机启动延迟…") { showsStartDelays = true }

                }.font(.caption)
            }
            .padding(24).frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
        }
    }
    private func summary(_ kind: XenResourceKind) -> some View {
        Button { section = kind } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(kind.title, systemImage: kind.symbol).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(state.records[kind]?.count ?? 0)")
                        .font(.title2.weight(.semibold)).monospacedDigit()
                    if kind == .vm {
                        Text("\(state.records[.vm]?.filter { $0.state == "Running" }.count ?? 0) 运行中")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .appSurface()
        }
        .buttonStyle(AppCardButtonStyle())
    }

    private var resourceList: some View {
        VStack(spacing: 0) {
            HStack {
                Text(section.title).font(.headline)
                Text("\(records.count)").foregroundStyle(.secondary).font(.callout.monospacedDigit())
                Spacer()
                if !selectedIDs.isEmpty {
                    Button("检查器", systemImage: "sidebar.right") { compactInspector = true }
                        .labelStyle(.iconOnly).help("查看所选资源")
                }
                if section == .vm {
                    Button("创建虚拟机", systemImage: "plus") { showsVMWizard = true }
                }
                if section == .network {
                    Button("创建网络", systemImage: "plus") { showsNetworkEditor = true }
                }
                LocalToolSearchField(prompt: "搜索名称或 UUID", text: $query, findTitle: "搜索集群资源")
            }.padding(.horizontal, 24).padding(.vertical, 12)
            if let error = state.errors[section] { AppBanner(error, severity: .error).padding(.horizontal, 24).padding(.bottom, 12) }
            Group {
                if section == .vm {
                    Table(records, selection: $selectedIDs, sortOrder: $sortOrder) {
                        TableColumn("名称", value: \.name) { record in
                            Label(record.name, systemImage: "desktopcomputer").fontWeight(.medium).lineLimit(1).help(record.name)
                        }.width(min: 150, ideal: 210)
                        TableColumn("状态") { record in AppStatusBadge(record.stateTitle, severity: record.powerSeverity) }.width(80)
                        TableColumn("主机") { record in Text(hostName(record)).foregroundStyle(.secondary).lineLimit(1).help(hostName(record)) }.width(min: 85, ideal: 120)
                        TableColumn("CPU") { record in Text("\(record["VCPUs_at_startup"].string) vCPU").monospacedDigit() }.width(65)
                        TableColumn("内存上限") { record in Text(XenFormat.bytes(record["memory_static_max"])).monospacedDigit() }.width(80)
                        TableColumn("IP 地址") { record in
                            let addresses = ipAddresses(record)
                            Text(addresses).foregroundStyle(.secondary).lineLimit(1).help(addresses)
                        }.width(min: 110, ideal: 150)
                    }.appTable()
                } else {
                    Table(records, selection: $selectedIDs, sortOrder: $sortOrder) {
                        TableColumn("名称", value: \.name) { record in
                            Label(record.name, systemImage: section.symbol).fontWeight(.medium).lineLimit(1).help(record.name)

                        }.width(min: 170, ideal: 260)
                        TableColumn("状态 / 类型") { record in
                            if section.api == "VM" { AppStatusBadge(record.stateTitle, severity: record.powerSeverity) }
                            else if section == .host { AppStatusBadge(resourceStatus(record), severity: record["enabled"].boolean ? .success : .neutral) }
                            else if section == .task { taskStatus(record["status"].string) }
                            else { Text(resourceStatus(record)).foregroundStyle(.secondary).lineLimit(1).help(resourceStatus(record)) }
                        }.width(min: 90, ideal: 120)
                        TableColumn("信息") { record in Text(resourceSummary(record)).foregroundStyle(.secondary).lineLimit(1).help(resourceSummary(record)) }
                    }.appTable()
                }
            }
            .appSelection($selectedIDs, visible: records.map(\.id), ready: state.records[section] != nil, actions: vmCommands)
            .contextMenu(forSelectionType: String.self) { ids in
                let targets = records.filter { ids.contains($0.id) }
                if !targets.isEmpty {
                    Button("查看所选资源") { selectedIDs = ids; compactInspector = true }
                    AppCopyButton("复制所选 UUID") { targets.map(\.uuid).joined(separator: "\n") }
                    if section == .vm {
                        saveServersButton(targets)
                        Divider()
                        powerActions(targets)
                    }
                }
                Button("全选可见资源") { selectedIDs = Set(records.map(\.id)) }
                Button("清除选择") { selectedIDs.removeAll() }.disabled(selectedIDs.isEmpty)
            } primaryAction: { ids in selectedIDs = ids; compactInspector = true }
            .overlay {
                if records.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "暂无\(section.title)" : "没有匹配的资源", systemImage: section.symbol,
                                           description: Text(state.loading.contains(section) ? "正在读取资源…" : "可刷新清单或调整搜索条件。"))
                        .frame(maxHeight: .infinity)
                }
            }
            if !selectedIDs.isEmpty {
                AppBatchBar(count: selectedIDs.count, clear: { selectedIDs.removeAll() }) {
                    if section == .vm {
                        let targets = selectedRecords
                        ViewThatFits(in: .horizontal) {
                            saveServersButton(targets).fixedSize()
                            saveServersButton(targets).labelStyle(.iconOnly).help("保存到服务器列表")
                        }
                        Menu("虚拟机操作") { powerActions(targets) }.disabled(batch.running)
                    }
                    Button("查看详情") { compactInspector = true }
                }
            }
            AppBatchFeedback(operation: batch)
        }
    }
    private var vmCommands: [AppCommand] {
        guard section == .vm, !batch.running, !selectedIDs.isEmpty else { return [] }
        let targets = selectedRecords
        guard !targets.isEmpty else { return [] }
        return [AppCommand("保存到服务器列表…") { saveAsServers(targets) }] + [XenPowerAction.start, .shutdown, .reboot].map { action in
            AppCommand("\(action.title) \(targets.count) 台虚拟机…") { batchRequest = BatchRequest(action: action, targets: targets, pool: state.poolUUID) }
        }
    }

    private func saveServersButton(_ targets: [XenRecord]) -> some View {
        Button("保存到服务器列表…", systemImage: "server.rack") { saveAsServers(targets) }
            .disabled(targets.isEmpty || batch.running)
    }

    @ViewBuilder private func powerActions(_ targets: [XenRecord]) -> some View {
        ForEach([XenPowerAction.start, .shutdown, .reboot]) { action in
            Button("\(action.title) \(targets.count) 台虚拟机…") {
                batchRequest = BatchRequest(action: action, targets: targets, pool: state.poolUUID)
            }.disabled(batch.running || targets.isEmpty)
        }
    }

    private func saveAsServers(_ targets: [XenRecord]) {
        let drafts = targets.compactMap { XenServerDraft(vm: $0, guestMetrics: guestMetrics) }
        guard !drafts.isEmpty else { return }
        addServers(drafts)
    }

    private func execute(_ request: BatchRequest) {
        let targets = Dictionary(uniqueKeysWithValues: request.targets.map { ($0.id, $0) })
        var unconfirmed = Set<String>()
        batch.run(ids: request.targets.map(\.id), title: request.action.title, operation: { id in
            guard let vm = targets[id] else { return }
            if unconfirmed.contains(id) { throw AppBatchSkip("\(vm.name) · 请先核对上次执行结果，再手动操作") }
            do { try await store.batchPower(cluster.id, pool: request.pool, record: vm, action: request.action) }
            catch let skip as AppBatchSkip { throw skip }
            catch {
                if (error as? XenError)?.outcomeUnknown == true { unconfirmed.insert(id); batch.cancel() }
                throw XenError.guarded("\(vm.name) · \(error.localizedDescription)")
            }
        }, completion: { selectedIDs.subtract($0) })
    }

    private func hostName(_ record: XenRecord) -> String {
        state.records[.host]?.first { $0.id == record["resident_on"].string }?.name ?? "—"
    }
    private func ipAddresses(_ record: XenRecord) -> String {
        let ips = XenServerDraft.reportedAddresses(vm: record, guestMetrics: guestMetrics)
        return ips.isEmpty ? "未上报" : ips.joined(separator: "、")
    }
    private func taskStatus(_ status: String) -> AppStatusBadge {
        switch status.lowercased() {
        case "pending": AppStatusBadge("进行中", severity: .inProgress)
        case "success": AppStatusBadge("已完成", severity: .success)
        case "failure": AppStatusBadge("失败", severity: .error)
        case "cancelling": AppStatusBadge("取消中", severity: .inProgress)
        case "cancelled": AppStatusBadge("已取消", severity: .neutral)
        default: AppStatusBadge(status.isEmpty ? "未知" : status, severity: .unknown)
        }
    }

    private func resourceStatus(_ record: XenRecord) -> String {
        switch section {
        case .host: record["enabled"].boolean ? "已启用" : "已禁用"
        case .storage: record["type"].string
        case .network: "网络"
        case .task: record["status"].string
        case .message: "优先级 \(record["priority"].string)"
        default: record["type"].string.isEmpty ? "—" : record["type"].string
        }
    }
    private func resourceSummary(_ record: XenRecord) -> String {
        switch section {
        case .host: record["address"].string
        case .vm, .template: "\(record["VCPUs_max"].string) vCPU · \(XenFormat.bytes(record["memory_static_max"]))"
        case .storage: "\(XenFormat.bytes(record["physical_utilisation"])) / \(XenFormat.bytes(record["physical_size"]))"
        case .disk: XenFormat.bytes(record["virtual_size"])
        case .message: record["body"].string
        default: record["name_description"].string.isEmpty ? record.uuid : record["name_description"].string
        }
    }
    @ViewBuilder private var activityBar: some View {
        let activities = store.activities.filter { $0.clusterID == cluster.id }
        if !activities.isEmpty {
            VStack(spacing: 0) {
                Divider()
                if let progress = store.transferProgress[cluster.id] {
                    HStack {
                        ProgressView(value: progress).frame(maxWidth: 260)
                        Text(progress, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
                        Spacer()
                        Button("取消传输") { store.cancelTransfer(cluster.id) }.buttonStyle(.borderless)
                    }.padding(.horizontal, 24).padding(.top, 12)
                }
                Button { showsTasks.toggle() } label: {
                    HStack {
                        if activities.contains(where: { !$0.finished }) { ProgressView().controlSize(.small) }
                        else { Image(systemName: "list.bullet.rectangle") }
                        Text(activities.first?.title ?? "任务").lineLimit(1)
                        Spacer()
                        Text(activities.first?.message ?? "正在执行…").lineLimit(1).foregroundStyle(.secondary)
                        Image(systemName: showsTasks ? "chevron.down" : "chevron.up")
                    }.font(.caption).padding(.horizontal, 24).padding(.vertical, 12).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if showsTasks {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(activities) { activity in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(activity.title).font(.callout.weight(.medium))
                                    Text(activity.message ?? "正在执行…").font(.caption).foregroundStyle(activity.unknown ? .orange : .secondary).textSelection(.enabled)
                                }
                            }
                        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 180)
                }
            }
        }
    }
}

enum XenFormat {
    static func bytes(_ value: XenValue) -> String {
        guard let amount = value.number, amount >= 0, amount < Double(Int64.max) else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(amount), countStyle: .binary)
    }
    static func value(_ value: XenValue) -> String {
        switch value {
        case .null: "—"
        case .bool(let flag): flag ? "是" : "否"
        case .array(let values): values.map { self.value($0) }.joined(separator: "、")
        case .dictionary(let fields): fields.keys.sorted().map { "\($0)：\(self.value(fields[$0]!))" }.joined(separator: "\n")
        default: value.string.isEmpty ? "—" : value.string
        }
    }
}
