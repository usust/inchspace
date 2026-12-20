import SwiftUI

struct RunnerLocalServicesView: View {
    @ObservedObject var store: RunnerStore
    @SceneStorage("runner.services.search") private var search = ""
    @State private var pendingAction: PendingServiceAction?
    @State private var logPresentation: ServiceLogPresentation?
    @Binding var showsAddService: Bool

    private var services: [RunnerService] {
        let keywords = search.split(whereSeparator: \Character.isWhitespace).map(String.init)
        guard !keywords.isEmpty else { return store.localServices }
        return store.localServices.filter { service in
            let text = [service.serviceName, service.displayName, service.identifier, service.detail ?? ""].joined(separator: " ")
            return keywords.allSatisfy { text.localizedCaseInsensitiveContains($0) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                LocalToolSearchField(prompt: "搜索服务名称或标识", text: $search, findTitle: "搜索本机服务")
                Button("刷新", systemImage: "arrow.clockwise") { Task { await store.refreshLocalServices() } }
                    .buttonStyle(WorkspaceOutlineButtonStyle())
                Spacer(minLength: 0)
            }.padding(.vertical, AppTokens.rowGap)
            List(services, selection: $selectedID) { service in
                serviceRow(service).tag(service.id).contextMenu { serviceActions(service) }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .overlay {
                if services.isEmpty {
                    AppEmptyState(search.isEmpty ? "没有已添加的服务" : "没有匹配的服务", symbol: "gearshape.2", description: search.isEmpty ? "添加本机服务后可查看状态和日志。" : "调整搜索条件以查看其他服务。", actionTitle: search.isEmpty ? "添加服务" : "清除搜索") {
                        if search.isEmpty { showsAddService = true } else { search = "" }
                    }
                }
            }
            .onKeyPress(.return) {
                guard let service = services.first(where: { $0.id == selectedID }) else { return .ignored }
                openLogs(service)
                return .handled
            }
            .appSurface(cornerRadius: AppTokens.radiusPanel)
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.cardPadding)
        .frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
        .onChange(of: store.requestedLocalServiceID, initial: true) { _, id in
            guard let id else { return }
            store.requestedLocalServiceID = nil
            guard let service = store.localServices.first(where: { $0.id == id }) else { return }
            search = service.identifier
            selectedID = id
        }
        .confirmationDialog(pendingRemoval.map { "移除“\($0.serviceName)”？" } ?? "移除服务？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }), titleVisibility: .visible) {
            Button("移除登记", role: .destructive) { if let pendingRemoval { store.removeManagedService(pendingRemoval) } }
        } message: { Text("只从运行中心移除登记，系统中的服务保持原状。") }
        .sheet(isPresented: $showsAddService) { RunnerAddServiceView(store: store) }
        .confirmationDialog(
            pendingAction?.title ?? "确认操作",
            isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }),
            titleVisibility: .visible
        ) {
            if let pendingAction {
                Button(pendingAction.buttonTitle, role: pendingAction.action == .stop ? .destructive : nil) {
                    Task { await store.operateLocalService(pendingAction.service, action: pendingAction.action) }
                    self.pendingAction = nil
                }
            }
            Button("取消", role: .cancel) { pendingAction = nil }
        } message: {
            Text(pendingAction?.service.requiresConfirmation == true
                 ? "这是 macOS 或系统范围的服务，操作可能影响系统功能和其他应用。"
                 : "这可能会影响正在使用该服务的应用。")
        }
        .sheet(item: $logPresentation) { presentation in
            ServiceTextLogView(title: presentation.title, text: presentation.text)
        }
    }

    @SceneStorage("runner.services.selection") private var selectedID: String?
    @State private var pendingRemoval: RunnerService?

    private func serviceRow(_ service: RunnerService) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            RunnerServiceIcon(service: service)
            VStack(alignment: .leading, spacing: 4) {
                Text(service.serviceName).font(.system(size: 15, weight: .medium)).lineLimit(1)
                Text(service.identifier).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).help(serviceMetadata(service))
            }
            Spacer()
            AppStatusBadge(service.state.title, severity: service.state.severity)
            if store.busyServiceIDs.contains(service.id) { ProgressView().controlSize(.small).accessibilityLabel("正在执行服务操作") }
            Menu("服务操作", systemImage: "ellipsis") { serviceActions(service) }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize().help("\(service.serviceName)的操作")
        }.frame(minHeight: AppTokens.minRowHeight)
    }

    @ViewBuilder private func serviceActions(_ service: RunnerService) -> some View {
        if !store.busyServiceIDs.contains(service.id) {
            if service.state == .running {
                Button("停止…") { pendingAction = PendingServiceAction(service: service, action: .stop) }
                Button("重启…") { pendingAction = PendingServiceAction(service: service, action: .restart) }
            } else {
                Button("启动") { Task { await store.operateLocalService(service, action: .start) } }
            }
        }
        Button("查看日志") { openLogs(service) }
        if store.isManaged(service) { Button("移除登记…", role: .destructive) { pendingRemoval = service } }
    }

    private func openLogs(_ service: RunnerService) {
        Task {
            let text = await store.localServiceLogs(service)
            logPresentation = ServiceLogPresentation(title: "\(service.serviceName) 日志", text: text)
        }
    }

    private func serviceMetadata(_ service: RunnerService) -> String {
        var values = [service.kind.title, service.isSystemService ? "系统范围" : "当前用户"]
        if let instanceName = service.instanceName { values.append("运行器：\(instanceName)") }
        if let detail = service.detail, !detail.isEmpty { values.append(detail) }
        return values.joined(separator: "  ·  ")
    }
}

private struct RunnerServiceIcon: View {
    let service: RunnerService

    var body: some View {
        let homebrew = service.kind == .homebrew
        let tint: Color = homebrew ? .orange : .indigo
        Image(systemName: homebrew ? "shippingbox" : "gearshape.2")
            .font(.system(size: 16, weight: .medium)).foregroundStyle(tint)
            .frame(width: 32, height: 32)
            .background(tint.opacity(0.13), in: .rect(cornerRadius: AppTokens.radiusControl))
            .accessibilityHidden(true)
    }
}

private struct RunnerAddServiceView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    @State private var search = ""
    @State private var manualEntry = ""
    @State private var kind: RunnerServiceKind = .launchd
    @State private var isSystemService = false
    @State private var errorMessage: String?
    @State private var showsManualEntry = false

    private var candidates: [RunnerService] {
        let keywords = search
            .split(whereSeparator: \Character.isWhitespace)
            .map { String($0).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        return store.discoverableLocalServices.filter { service in
            guard !store.isManaged(service) else { return false }
            guard !keywords.isEmpty else { return true }
            let searchableText = [
                service.displayName,
                service.identifier,
                service.detail ?? "",
                service.kind.title,
                service.isSystemService ? "系统范围" : "当前用户",
                service.state.title
            ]
            .joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            return keywords.allSatisfy(searchableText.contains)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                AppFeatureTitle("添加本机服务", tool: .runner)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(AppTokens.compactMargin)

            VStack(alignment: .leading, spacing: 12) {
                LocalToolSearchField(prompt: "搜索服务名称或标识", text: $search, findTitle: "搜索可添加的服务")

                ScrollView {
                    LazyVStack(spacing: 0) {
                        if candidates.isEmpty {
                            ContentUnavailableView(
                                "没有找到服务",
                                systemImage: "magnifyingglass"
                            )
                            .frame(maxWidth: .infinity, minHeight: 270)
                        }
                        ForEach(candidates) { service in
                            HStack(spacing: 12) {
                                RunnerServiceIcon(service: service)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(service.serviceName).font(.body.weight(.medium)).lineLimit(1)
                                    Text(service.identifier)
                                        .font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                    Text(service.kind.title
                                         + (service.isSystemService ? "  ·  系统范围" : "  ·  当前用户")
                                         + (service.instanceName.map { "  ·  运行器：\($0)" } ?? "")
                                         + (service.detail.map { "  ·  \($0)" } ?? ""))
                                        .font(.caption2).foregroundStyle(.tertiary)
                                }
                                Spacer()
                                AppStatusBadge(service.state.title, severity: service.state.severity)
                                Button("添加") { add(service) }.buttonStyle(WorkspaceOutlineButtonStyle())
                                    .accessibilityLabel("添加 \(service.serviceName)")
                            }
                            .padding(.horizontal, 12).frame(minHeight: 66)
                            Divider().padding(.leading, 56)
                        }
                    }
                }
                .appSurface(cornerRadius: AppTokens.radiusPanel)

                DisclosureGroup("找不到服务？按标识高级添加", isExpanded: $showsManualEntry) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            TextField("服务标识，例如 ddns-go 或 actions.runner.example", text: $manualEntry)
                                .textFieldStyle(.roundedBorder)
                            Picker("类型", selection: $kind) {
                                Text("macOS 服务").tag(RunnerServiceKind.launchd)
                                Text("Homebrew").tag(RunnerServiceKind.homebrew)
                            }
                            .labelsHidden().frame(width: 130)
                            Button("添加", action: addManual).buttonStyle(.borderedProminent)
                        }
                        if kind == .launchd {
                            Toggle("系统范围服务", isOn: $isSystemService)
                                .help("普通用户服务请保持关闭。只有 system 域服务才需要开启。")
                        }
                        if let errorMessage {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.red)
                        }
                    }
                    .padding(.top, 12)
                }
                .font(.subheadline)
            }
            .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.compactMargin)
        }
        .frame(width: 640, height: 520)

        .task {
            await store.refreshLocalServices()
        }
    }

    private func add(_ service: RunnerService) {
        store.addManagedService(RunnerManagedService(
            identifier: service.identifier,
            displayName: service.serviceName,
            kind: service.kind,
            isSystemService: service.isSystemService
        ))
    }

    private func addManual() {
        guard let identifier = RunnerServiceIdentifierParser.parse(manualEntry) else {
            errorMessage = "请输入有效的服务标识，或粘贴 launchctl list 中的一整行。"
            return
        }
        let displayName = identifier.split(separator: ".").last.map(String.init) ?? identifier
        store.addManagedService(RunnerManagedService(
            identifier: identifier,
            displayName: displayName,
            kind: kind,
            isSystemService: kind == .launchd && isSystemService
        ))
        manualEntry = ""
        errorMessage = nil
    }
}

private extension RunnerServiceState {
    var severity: AppSeverity {
        switch self {
        case .running: .success
        case .failed: .error
        case .stopped: .neutral
        case .unknown: .unknown
        }
    }
}

private struct PendingServiceAction: Identifiable {
    let id = UUID()
    let service: RunnerService
    let action: RunnerServiceAction
    var title: String { "\(buttonTitle)“\(service.displayName)”？" }
    var buttonTitle: String {
        switch action { case .start: "启动"; case .stop: "停止"; case .restart: "重启" }
    }
}

struct ServiceLogPresentation: Identifiable {
    let id = UUID()
    let title: String
    let text: String
}

struct ServiceTextLogView: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                AppFeatureTitle(title, tool: .runner).help(title)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(AppTokens.compactMargin)
            Divider()
            ScrollView {
                Text(text.isEmpty ? "暂无日志。" : text)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(20)
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.82))
        }
        .frame(minWidth: 760, minHeight: 520)
    }
}
