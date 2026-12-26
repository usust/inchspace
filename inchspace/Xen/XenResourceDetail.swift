import SwiftUI

struct XenResourceDetail: View {
    @ObservedObject var store: XenStore
    let cluster: XenCluster
    let record: XenRecord
    let back: () -> Void
    let saveAsServer: () -> Void
    var openResource: ((XenRecord) -> Void)? = nil
    @State private var tab = "概览"
    @State private var unavailableReason: String?
    @State private var cancelsTask = false
    @State private var confirmation: XenPowerAction?
    @State private var showsMetadata = false
    @State private var showsSnapshot = false
    @State private var snapshotName = ""
    @State private var confirmsProtection = false
    @State private var showsDelete = false
    @State private var showsConfiguration = false
    @State private var showsClone = false
    @State private var showsDeviceEditor = false
    @State private var showsStorageEditor = false
    @State private var showsAdvanced = false
    @State private var showsResize = false
    @State private var convertsTemplate = false
    @State private var resizeGiB = ""
    @State private var deletesResource = false
    @State private var deviceConfirmation: XenDeviceIntent?
    @State private var cloneName = ""
    @State private var restoresSnapshot = false
    @State private var deletesSpecialObject = false
    @State private var related: [String: XenValue] = [:]
    @State private var relatedError: String?
    @State private var relatedLoading = false
    @State private var loadRevision = UUID()
    private var deletionProtected: Bool { record["blocked_operations"].dictionary["destroy"] != nil }
    private var busy: Bool { store.isBusy(record, cluster: cluster.id) }
    private var tabs: [String] {
        if record.isVM { return ["概览", "配置", "存储", "网络", "快照"] }
        switch record.kind {
        case .host: return ["概览", "网络", "存储", "详细信息"]
        case .storage: return ["概览", "虚拟磁盘", "连接", "详细信息"]
        case .network: return ["概览", "物理接口", "虚拟网卡", "详细信息"]
        default: return ["概览", "详细信息"]
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: back) { Image(systemName: "chevron.left") }.buttonStyle(.borderless).help("返回清单").accessibilityLabel("返回资源清单")
                AppIconTile(symbol: record.kind.symbol, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.name).font(.title2.weight(.semibold)).lineLimit(2)
                    if record.isVM { AppStatusBadge(record.stateTitle, severity: record.powerSeverity) }
                    else { Text(record.kind.title).font(.callout).foregroundStyle(.secondary) }
                }
                Spacer()
                if record.isVM {
                    if record.state == "Running" {
                        Button("控制台", systemImage: "display") {
                            check { Task { await store.openConsole(cluster.id, vm: record) } }
                        }.buttonStyle(.bordered)
                    }
                    powerActions
                }
                Menu {
                    if record.isVM {
                        Button("保存到服务器列表…", systemImage: "server.rack", action: saveAsServer)
                        Divider()
                    }
                    if [.vm, .template, .storage, .network, .host, .pool].contains(record.kind) {
                        Button("编辑名称与简介…") { check { showsMetadata = true } }
                    }
                    if record.isVM {
                        Button("转换为模板…") {
                            check(record.state == "Halted", reason: "请先关闭虚拟机，再将其转换为模板。") { convertsTemplate = true }
                        }
                        Button("导出 XVA…") {
                            check(record.permits("export") || record.permits("checkpoint") || XenPowerAction.shutdown.available(for: record),
                                  reason: "服务器当前不允许导出此虚拟机。请检查电源状态和资源池权限。") {
                                Task { await store.exportXVA(cluster, vm: record) }
                            }
                        }
                        Button("添加磁盘或 ISO…") { check { showsStorageEditor = true } }
                        Button("添加虚拟网卡…") { check { showsDeviceEditor = true } }
                        Button("高级配置…") { check { showsAdvanced = true } }
                        Button("计算与启动配置…") { check { showsConfiguration = true } }
                        Button(deletionProtected ? "取消删除保护…" : "启用删除保护…") { check { confirmsProtection = true } }
                        Button("创建快照…", systemImage: "camera") {
                            check(record.permits("snapshot"), reason: "服务器当前不允许创建快照。请检查虚拟机状态和存储配置。") {
                                snapshotName = "\(record.name) 快照"
                                showsSnapshot = true
                            }
                        }
                        Divider()
                        Button("删除虚拟机…", role: .destructive) {
                            check(record.state == "Halted" && record.permits("destroy"), reason: "请先关闭虚拟机，并确认服务器允许删除此对象。") { showsDelete = true }
                        }
                    }
                    if [.template, .snapshot].contains(record.kind) {
                        Button("导出 XVA…") {
                            check(record.permits("export"), reason: "服务器当前不允许导出此对象。请检查资源池权限。") {
                                Task { await store.exportXVA(cluster, vm: record) }
                            }
                        }
                    }
                    if record.kind == .template {
                        Button("从模板创建虚拟机…") {
                            check(record.permits("clone"), reason: "服务器当前不允许克隆此模板。请刷新模板状态后重试。") {
                                cloneName = "\(record.name) 副本"
                                showsClone = true
                            }
                        }
                    }
                    if record.kind == .snapshot {
                        Button("恢复快照…") {
                            check(record.permits("revert"), reason: "服务器当前不允许恢复此快照。请先检查原虚拟机是否已关机。") { restoresSnapshot = true }
                        }
                    }
                    if [.template, .snapshot].contains(record.kind) {
                        Button("删除\(record.kind.title)…", role: .destructive) {
                            check(record.permits("destroy") && !record["other_config"].dictionary["default_template", default: .null].boolean,
                                  reason: "系统默认模板受保护。请确认当前对象允许删除。") { deletesSpecialObject = true }
                        }
                    }
                    if record.kind == .storage {
                        Button("导入 XVA…") {
                            check(record["type"].string != "iso", reason: "ISO 仓库只存放光盘镜像。请选择用于虚拟磁盘的存储仓库。") {
                                Task { await store.importXVA(cluster, storage: record) }
                            }
                        }
                        Button("扫描存储仓库") {
                            check(record.permits("scan"), reason: "服务器当前不允许扫描此仓库。请检查仓库连接和资源池权限。") {
                                Task { await store.perform(cluster.id, title: "扫描存储", record: record) { client, identity in
                                    try await client.scanStorage(record, identity: identity)
                                } }
                            }
                        }
                    }
                    if record.kind == .disk {
                        Button("扩大虚拟磁盘…") {
                            check(record.permits("resize") || record.permits("resize_online"), reason: "服务器当前不允许扩容。请检查磁盘连接状态及存储配置。") {
                                resizeGiB = String(format: "%.1f", (record["virtual_size"].number ?? 0) / 1_073_741_824)
                                showsResize = true
                            }
                        }
                        Button("删除未使用的磁盘…", role: .destructive) {
                            check(record.permits("destroy") && record["VBDs"].array.isEmpty, reason: "请先解除设备关联，并确认磁盘允许删除。") { deletesResource = true }
                        }
                    }
                    if record.kind == .network {
                        Button("删除空网络…", role: .destructive) {
                            check(record.permits("destroy") && record["PIFs"].array.isEmpty && record["VIFs"].array.isEmpty,
                                  reason: "请先解除所有网络接口关联，并确认网络允许删除。") { deletesResource = true }
                        }
                    }
                    if record.kind == .task {
                        Button("取消服务器任务…", role: .destructive) {
                            check(record.permits("cancel"), reason: "服务器没有允许取消此任务。请刷新状态后重试。") { cancelsTask = true }
                        }
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).buttonStyle(.borderless).fixedSize().help("资源操作").accessibilityLabel("资源操作")
            }.padding(.horizontal, AppTokens.pageMargin).padding(.vertical, 12)
            if busy { ProgressView("正在处理资源操作…").controlSize(.small).padding(.bottom, AppTokens.inlineGap) }
            if let unavailableReason { AppBanner(unavailableReason, severity: .warning).padding(.horizontal, 12) }
            Picker("详情栏目", selection: $tab) { ForEach(tabs, id: \.self) { Text($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 520).padding(.horizontal, 24).padding(.bottom, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if tab == "概览" { overview }
                    else if tab == "配置" { configuration }
                    else if ["存储", "网络", "快照", "虚拟磁盘", "连接", "物理接口", "虚拟网卡"].contains(tab) { relatedContent }
                    else { rawDetails }
                }
                .padding(24).frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .confirmationDialog(deletionProtected ? "取消“\(record.name)”的删除保护？" : "为“\(record.name)”启用删除保护？", isPresented: $confirmsProtection) {
            Button(deletionProtected ? "取消删除保护" : "启用删除保护", role: deletionProtected ? .destructive : nil) {
                let enabled = !deletionProtected
                Task { await store.perform(cluster.id, title: "修改删除保护", record: record) { client, identity in
                    try await client.setDeletionProtection(record, enabled: enabled, identity: identity)
                } }
            }
        } message: { Text(deletionProtected ? "取消后，具备权限的用户可以删除此虚拟机。" : "启用后，需先取消保护才能删除此虚拟机。") }
        .confirmationDialog("取消“\(record.name)”？", isPresented: $cancelsTask) {
            Button("取消任务", role: .destructive) { Task { await store.perform(cluster.id, title: "取消任务", record: record) { client, identity in try await client.cancelTask(record, identity: identity) } } }
        } message: { Text("将向服务器提交取消请求，正在进行的工作可能中断。") }
        .confirmationDialog("将“\(record.name)”转换为模板？", isPresented: $convertsTemplate) {
            Button("转换为模板") {
                Task {
                    await store.perform(cluster.id, title: "转换为模板", record: record) { client, identity in try await client.convertToTemplate(record, identity: identity) }
                    await store.refresh(cluster.id, kind: .template)
                }
            }
        } message: { Text("转换后不再作为普通虚拟机运行，可从模板创建新的虚拟机。") }
        .alert("扩大虚拟磁盘", isPresented: $showsResize) {
            TextField("新容量（GiB）", text: $resizeGiB)
            Button("取消", role: .cancel) {}
            Button("扩大") {
                guard let gib = Double(resizeGiB), gib.isFinite, gib > 0, gib < 8_388_608 else { store.error = "请输入有效的 GiB 容量。"; return }
                Task { await store.perform(cluster.id, title: "扩大磁盘", record: record) { client, identity in try await client.resizeDisk(record, bytes: Int64(gib * 1_073_741_824), identity: identity) } }
            }
        } message: { Text("只扩大虚拟磁盘容量，来宾分区与文件系统需另行扩展。") }
        .confirmationDialog("删除“\(record.name)”？", isPresented: $deletesResource) {
            Button("删除", role: .destructive) {
                Task { await store.perform(cluster.id, title: "删除\(record.kind.title)", record: record) { client, identity in
                    if record.kind == .disk { try await client.deleteUnusedDisk(record, identity: identity) }
                    else if record.kind == .network { try await client.deleteNetwork(record, identity: identity) }
                } }
            }
        } message: { Text("此操作无法撤销。仅允许删除未关联设备的资源。") }
        .sheet(isPresented: $showsAdvanced) { XenAdvancedEditor(store: store, cluster: cluster, vm: record) }
        .sheet(isPresented: $showsStorageEditor, onDismiss: { Task { await loadRelated() } }) { XenStorageEditor(store: store, cluster: cluster, vm: record) }
        .sheet(isPresented: $showsDeviceEditor, onDismiss: { Task { await loadRelated() } }) { XenDeviceEditor(store: store, cluster: cluster, vm: record) }
        .confirmationDialog("确认设备操作？", isPresented: Binding(get: { deviceConfirmation != nil }, set: { if !$0 { deviceConfirmation = nil } })) {
            if let intent = deviceConfirmation {
                Button(intent.title, role: intent.operation == "destroy" ? .destructive : nil) {
                    deviceConfirmation = nil
                    Task {
                        await store.perform(cluster.id, title: intent.title, record: record) { client, identity in
                            try await client.changeDevice(record, api: intent.api, ref: intent.ref, uuid: intent.uuid, operation: intent.operation, identity: identity)
                        }
                        await loadRelated()
                    }
                }
            }
        } message: { Text("设备操作可能中断来宾的网络或存储访问。移除磁盘设备时保留虚拟磁盘。") }
        .sheet(isPresented: $showsConfiguration) { XenConfigurationEditor(store: store, cluster: cluster, record: record) }
        .alert("从模板创建虚拟机", isPresented: $showsClone) {
            TextField("虚拟机名称", text: $cloneName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                Task { await store.perform(cluster.id, title: "从模板创建", record: record) { client, identity in
                    try await client.createFromTemplate(record, name: cloneName, identity: identity)
                }; await store.refresh(cluster.id, kind: .vm) }
            }
        } message: { Text("在当前资源池创建并保留模板原有磁盘与网络配置，不自动启动。") }
        .confirmationDialog("恢复“\(record.name)”快照？", isPresented: $restoresSnapshot) {
            Button("恢复快照", role: .destructive) {
                Task { await store.perform(cluster.id, title: "恢复快照", record: record) { client, identity in
                    try await client.restoreSnapshot(record, identity: identity)
                } }
            }
        } message: { Text("原虚拟机必须已关机，恢复会覆盖其当前配置与磁盘状态。") }
        .confirmationDialog("删除“\(record.name)”？", isPresented: $deletesSpecialObject) {
            Button("删除", role: .destructive) {
                Task { await store.perform(cluster.id, title: "删除\(record.kind.title)", record: record) { client, identity in
                    try await client.deleteSnapshotOrTemplate(record, identity: identity)
                } }
            }
        } message: { Text("仅删除对象，保留虚拟磁盘。默认系统模板不可删除。") }
        .sheet(isPresented: $showsMetadata) { XenMetadataEditor(store: store, cluster: cluster, record: record) }
        .alert(confirmation.map { "\($0.title)“\(record.name)”？" } ?? "确认操作", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } })) {
            Button("取消", role: .cancel) { confirmation = nil }
            if let action = confirmation {
                Button(action.title, role: action == .forceShutdown ? .destructive : nil) {
                    confirmation = nil
                    Task { await store.power(cluster.id, record: record, action: action) }
                }
            }
        } message: { Text(confirmation == .forceShutdown ? "强制关机可能导致来宾数据丢失。" : "操作将提交到当前资源池，执行期间请等待结果。") }
        .alert("创建快照", isPresented: $showsSnapshot) {
            TextField("快照名称", text: $snapshotName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let name = snapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                Task { await store.perform(cluster.id, title: "创建快照", record: record) { client, identity in
                    try await client.snapshot(record, name: name, identity: identity)
                } }
            }
        }
        .confirmationDialog("删除“\(record.name)”？", isPresented: $showsDelete) {
            Button("删除虚拟机", role: .destructive) {
                Task { await store.perform(cluster.id, title: "删除虚拟机", record: record) { client, identity in try await client.deleteVM(record, identity: identity) } }
            }
        } message: { Text("仅删除 VM 对象，保留虚拟磁盘。此操作无法撤销。") }
        .onChange(of: busy) { _, busy in if !busy { unavailableReason = nil } }
        .task(id: tab) { await loadRelated() }
    }
    private func check(_ allowed: Bool = true, reason: String = "", action: () -> Void) {
        if busy { unavailableReason = "此资源正在执行其他操作。请等待完成后重试。" }
        else if !allowed { unavailableReason = reason }
        else { unavailableReason = nil; action() }
    }

    private var powerActions: some View {
        HStack(spacing: 12) {
            if let action = XenPowerAction.allCases.first(where: { [.start, .unpause, .resume].contains($0) && $0.available(for: record) }) {
                Button(action.title, systemImage: "play.fill") { check { confirmation = action } }
                    .buttonStyle(.bordered)
            }
            Menu("电源", systemImage: "power") {
                ForEach(XenPowerAction.allCases) { action in
                    Button(action.title, role: action == .forceShutdown ? .destructive : nil) {
                        check(action.available(for: record), reason: "服务器未允许对当前状态的虚拟机执行“\(action.title)”。请刷新后查看。") { confirmation = action }
                    }
                }
            }
        }
    }
    private var overview: some View {
        VStack(alignment: .leading, spacing: 24) {
            if record.isVM {
                HStack(spacing: 32) {
                    metric("CPU", "\(record["VCPUs_at_startup"].string) vCPU")
                    metric("内存上限", XenFormat.bytes(record["memory_static_max"]))
                    metric("状态", record.stateTitle)
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .appSurface()
            }
            if (record.isVM && record.state == "Running") || record.kind == .host {
                XenMonitoringView(store: store, cluster: cluster, record: record)
            }
            VStack(alignment: .leading, spacing: 16) {
                Text("基础信息").font(.headline)
                info("名称", record.name)
                info("UUID", record.uuid)
                if !record["name_description"].string.isEmpty { info("简介", record["name_description"].string) }
                ForEach(overviewFields, id: \.0) { key, title in
                    if record.fields[key] != nil { info(title, displayField(key, record[key])) }
                }
            }
            .padding(20)
            .appSurface()
        }
    }
    private var configuration: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("计算资源").font(.headline)
            info("vCPU", record["VCPUs_at_startup"].string)
            info("vCPU 上限", record["VCPUs_max"].string)
            info("固定内存下限", XenFormat.bytes(record["memory_static_min"]))
            info("动态内存下限", XenFormat.bytes(record["memory_dynamic_min"]))
            info("动态内存上限", XenFormat.bytes(record["memory_dynamic_max"]))
            info("启动内存上限", XenFormat.bytes(record["memory_static_max"]))
            Divider()
            Text("启动配置").font(.headline)
            info("启动顺序", XenFormat.value(record["HVM_boot_params"]))
            info("启动延迟", record["start_delay"].string)
            info("删除保护", record["blocked_operations"].dictionary["destroy"] == nil ? "未启用" : "已启用")
        }
    }
    private var relatedContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(record.isVM && tab == "存储" ? "虚拟磁盘与光驱" : tab).font(.headline)
            if relatedLoading { ProgressView().controlSize(.small) }
            if let relatedError { AppBanner(relatedError, severity: .error) }
            if related.isEmpty && !relatedLoading && relatedError == nil {
                Text("暂无\(tab)").foregroundStyle(.secondary)
            }
            ForEach(related.keys.sorted(), id: \.self) { key in
                let fields = related[key]?.dictionary ?? [:]
                VStack(alignment: .leading, spacing: 8) {
                    if tab == "快照", let openResource {
                        Button(fields["name_label"]?.string ?? "快照") { openResource(XenRecord(id: key, kind: .snapshot, fields: fields)) }.buttonStyle(.link)
                    } else {
                        Text(fields["name_label"]?.string ?? fields["device"]?.string.mapDeviceName(record.kind == .host || tab == "物理接口" ? "物理接口" : tab) ?? "设备")
                            .font(.callout.weight(.medium))
                    }
                    if record.isVM && tab != "快照" {
                        HStack {
                            ForEach(tab == "网络" ? ["plug", "unplug", "destroy"] : ["plug", "unplug", "eject", "destroy"], id: \.self) { operation in
                                let title = ["plug": "连接", "unplug": "断开", "destroy": "移除", "eject": "弹出光盘"][operation] ?? operation
                                Button(title) {
                                    check(fields["allowed_operations"]?.array.contains(.string(operation)) == true, reason: "服务器当前不允许对该设备执行“\(title)”。请检查设备连接状态。") {
                                        deviceConfirmation = XenDeviceIntent(api: tab == "网络" ? "VIF" : "VBD", ref: key, uuid: fields["uuid"]?.string ?? "", operation: operation, title: title)
                                    }
                                }
                            }
                        }.buttonStyle(.borderless).font(.caption)
                    }
                    ForEach(fields.keys.sorted().filter { ["VDI", "SR", "host", "device", "VLAN", "type", "mode", "currently_attached", "network", "MAC", "MTU", "IP", "virtual_size", "power_state", "snapshot_time"].contains($0) }, id: \.self) { field in
                        info(fieldTitle(field), displayField(field, fields[field]!))
                    }
                }.padding(.vertical, 12)
                Divider()
            }
        }
    }
    private var rawDetails: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("详细信息").font(.headline)
            ForEach(record.fields.keys.sorted().filter { !["session", "session_id", "password"].contains($0.lowercased()) }, id: \.self) { key in
                info(fieldTitle(key), XenFormat.value(record[key]))
            }
        }
    }
    private var overviewFields: [(String, String)] {
        switch record.kind {
        case .host: [("address", "管理地址"), ("enabled", "已启用"), ("software_version", "系统版本"), ("cpu_info", "CPU"), ("memory_total", "内存")]
        case .storage: [("type", "存储类型"), ("shared", "共享存储"), ("physical_size", "总容量（字节）"), ("physical_utilisation", "已用容量（字节）")]
        case .network: [("bridge", "网桥"), ("MTU", "MTU"), ("managed", "受管网络")]
        case .disk: [("virtual_size", "虚拟容量（字节）"), ("read_only", "只读"), ("sharable", "可共享")]
        case .task: [("status", "状态"), ("progress", "进度"), ("error_info", "错误信息")]
        case .message: [("body", "内容"), ("priority", "优先级"), ("timestamp", "时间")]
        default: [("power_state", "电源状态"), ("resident_on", "所属主机"), ("snapshot_time", "快照时间")]
        }
    }
    private func info(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 24) {
            Text(title).foregroundStyle(.secondary).frame(width: 150, alignment: .leading)
            Text(value.isEmpty ? "—" : value).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }
    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func displayField(_ key: String, _ value: XenValue) -> String {
        if key == "power_state" { return record.stateTitle }
        if key == "type", value.string == "CD" { return "光驱" }
        if key == "type", value.string == "Disk" { return "磁盘" }
        if ["virtual_size", "memory_total", "physical_size", "physical_utilisation"].contains(key) { return XenFormat.bytes(value) }
        let kinds: [String: XenResourceKind] = ["VDI": .disk, "SR": .storage, "host": .host, "resident_on": .host, "network": .network]
        if let kind = kinds[key], let target = store.state(cluster.id).records[kind]?.first(where: { $0.id == value.string }) { return target.name }
        return XenFormat.value(value)
    }
    private func fieldTitle(_ key: String) -> String {
        ["currently_attached": "已连接", "network": "所属网络", "VDI": "虚拟磁盘", "type": "类型", "mode": "访问模式", "power_state": "状态", "snapshot_time": "创建时间"][key] ?? key
    }
    private func loadRelated() async {
        let currentTab = tab
        let revision = UUID()
        loadRevision = revision
        related = [:]; relatedError = nil
        guard ["存储", "网络", "快照", "虚拟磁盘", "连接", "物理接口", "虚拟网卡"].contains(currentTab) else { return }
        relatedLoading = true
        defer { if loadRevision == revision { relatedLoading = false } }
        do {
            let api: String
            if record.isVM { api = currentTab == "存储" ? "VBD" : currentTab == "网络" ? "VIF" : "VM" }
            else if record.kind == .host { api = currentTab == "网络" ? "PIF" : "PBD" }
            else if record.kind == .storage { api = currentTab == "虚拟磁盘" ? "VDI" : "PBD" }
            else { api = currentTab == "物理接口" ? "PIF" : "VIF" }
            let values = try await store.relatedRecords(cluster.id, api: api)
            guard loadRevision == revision else { return }
            related = values.filter { _, value in
                let fields = value.dictionary
                if record.isVM { return currentTab == "快照" ? fields["snapshot_of"]?.string == record.id : fields["VM"]?.string == record.id }
                if record.kind == .host { return fields["host"]?.string == record.id }
                if record.kind == .storage { return fields["SR"]?.string == record.id }
                return fields["network"]?.string == record.id
            }
        } catch { if loadRevision == revision { relatedError = error.localizedDescription } }
    }
}

private extension String {
    func mapDeviceName(_ tab: String) -> String { "\(tab == "物理接口" ? "物理接口" : tab == "网络" ? "虚拟网卡" : "设备") \(self)" }
}

private struct XenMetadataEditor: View {
    @ObservedObject var store: XenStore
    let cluster: XenCluster
    let record: XenRecord
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var description = ""
    @State private var saving = false
    var body: some View {
        AppEditorSheet("名称与简介", subtitle: record.name, width: AppTokens.sheetCompact) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                TextField("名称", text: $name)
                TextEditor(text: $description).frame(height: 120).border(Color(nsColor: .separatorColor))
                    .accessibilityLabel("简介")
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            Button(saving ? "正在保存…" : "保存") {
                saving = true
                store.error = nil
                Task {
                    await store.perform(cluster.id, title: "保存名称与简介", record: record) { client, identity in
                        try await client.updateMetadata(record, name: name, description: description, identity: identity)
                    }
                    saving = false
                    if store.error == nil { dismiss() }
                }
            }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .onAppear { name = record.name; description = record["name_description"].string }
        .interactiveDismissDisabled(saving)
    }
}

private struct XenDeviceIntent {
    let api: String
    let ref: String
    let uuid: String
    let operation: String
    let title: String
}

extension XenRecord {
    var powerSeverity: AppSeverity {
        switch state {
        case "Running": .success
        case "Halted", "Paused", "Suspended": .neutral
        default: .unknown
        }
    }
}
