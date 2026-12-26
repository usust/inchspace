import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AIChatAssistantToggle: View {
    @Bindable var chat: AIChatSession
    let insertExample: (String) -> Void
    @State private var hovered = false

    var body: some View {
        let enabled = chat.assistantEnabled
        let background = enabled ? Color.accentColor.opacity(hovered ? 0.18 : 0.12)
                                 : (hovered ? AppTokens.surfaceHover : AppTokens.surfaceInset)
        Toggle(isOn: $chat.assistantEnabled) {
            HStack(spacing: 5) {
                Image(systemName: enabled ? "checkmark.circle.fill" : "circle")
                Text("智能助手")
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(enabled ? Color.accentColor : .secondary)
            .padding(.horizontal, 9).frame(height: 28)
            .background(background, in: Capsule())
            .contentShape(Capsule())
        }
        .toggleStyle(.button).buttonStyle(.plain).fixedSize()
        .onHover { hovered = $0 }
        .disabled(chat.info.isGenerating)
        .accessibilityIdentifier("aiChat.assistant")
        .accessibilityLabel("智能助手")
        .help(enabled ? "按「设置 → AI」中的智能助手权限使用内置工具。点击切换为普通对话，右键可插入提问示例。"
                      : "当前为普通对话。点击开启智能助手，允许模型按需申请使用内置工具。")
        .contextMenu {
            if enabled {
                Section("插入提问示例") {
                    ForEach(SidebarDestination.allCases) { module in
                        let tools = AIChatTool.allCases.filter {
                            FeatureCapabilityRegistry.allows($0) && $0.destination == module
                        }
                        if !tools.isEmpty {
                            Menu(module.title, systemImage: module.systemImage) {
                                ForEach(tools, id: \.self) { tool in
                                    Button(tool.title) { insertExample(tool.example) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// The card and its target picker belong to one specific approval. No default keyboard action grants consent.
struct AIChatApprovalCard: View {
    let store: AIChatStore
    let chat: AIChatSession
    let approval: AIChatApproval
    @State private var showingChoices = false
    @State private var refreshID = UUID()
    @State private var filePanel: NSOpenPanel?
    @State private var loadingFile = false
    @State private var contentHeight: CGFloat = 128
    @State private var ready = false

    @Environment(\.openDestination) private var openDestination
    private var tool: AIChatTool { approval.action.tool }
    private var sharing: Bool { approval.preview != nil }
    private var current: Bool { store.selected === chat && chat.approval === approval }
    private var canConfirm: Bool { ready && current && approval.canApprove && !loadingFile && filePanel == nil && !showingChoices }
    private var title: String { sharing ? "发送工具结果？" : approval.action.title }
    private var approveTitle: String {
        if sharing { return "仅本次发送" }
        if approval.selectionOnly { return "继续" }
        if tool == .openBitwarden { return "在本机查询" }
        return tool.isOperation ? "本次执行" : "本次读取"
    }

    var body: some View {
        Group {
            if approval.choosingPermissions {
                AIChatPermissionChoice(store: store, chat: chat, approval: approval, ready: ready)
            } else { confirmation }
        }
        .font(.callout).padding(AppTokens.rowGap)
        .background(AppTokens.surfaceCard, in: .rect(cornerRadius: AppTokens.radiusPanel))
        .overlay {
            RoundedRectangle(cornerRadius: AppTokens.radiusPanel).strokeBorder(AppTokens.separator).allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("aiChat.approval")
        .onAppear { AccessibilityNotification.Announcement("等待确认，\(title)").post() }
        // Do not reuse a double click for the next approval.
        .task(id: approval.id) {
            ready = false
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            ready = true
        }
        .onDisappear { filePanel?.cancel(nil) }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack(spacing: 6) {
                Image(systemName: sharing ? "arrow.up.circle" : "hand.raised")
                    .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            }
            ScrollView {
                details
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = ceil($0) }
            }
            .frame(minHeight: 44, maxHeight: min(approval.target == nil ? 128 : 170, max(44, contentHeight)))
            .scrollBounceBehavior(.basedOnSize)
            if let acknowledgement = approval.acknowledgement, approval.target != nil {
                if case .archive(let snapshot, _) = approval.target, let disclosure = snapshot.disclosure {
                    Text(verbatim: disclosure).font(.callout.weight(.medium)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(acknowledgement, isOn: Binding(get: { approval.acknowledged }, set: { approval.acknowledged = $0 }))
                    .toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("aiChat.approval.acknowledgement")
            }
            HStack(spacing: AppTokens.inlineGap) {
                if !sharing { targetPicker }
                Spacer(minLength: 0)
                Button(sharing ? "不发送" : "拒绝") { store.respond(to: approval, in: chat, allow: false) }
                    .accessibilityIdentifier("aiChat.approval.deny")
                Button(approveTitle) {
                    guard canConfirm else { return }
                    ready = false
                    store.respond(to: approval, in: chat, allow: true)
                }
                    .buttonStyle(.borderedProminent).disabled(!canConfirm)
                    .accessibilityIdentifier("aiChat.approval.approve")
            }
            .buttonStyle(.bordered)
        }
    }

    private var details: some View {
        let model = approval.model
        return VStack(alignment: .leading, spacing: 5) {
            if !sharing {
                if let plan = approval.plan {
                    AIChatConfigurationPreview(plan: plan) {
                        if approval.selectionOnly && !plan.needsSelection && !plan.hasRisk {
                            store.respond(to: approval, in: chat, allow: true)
                        }
                    }
                }
                if let query = approval.action.bitwardenQuery {
                    Text(verbatim: "搜索「\(query)」").fontWeight(.semibold)
                }
                if let target = approval.target {
                    Text(verbatim: target.title).fontWeight(.semibold)
                    Text(verbatim: target.detail).font(tool == .archiveOrganize ? .callout : .callout.monospaced())
                }
                if tool != .archiveOrganize || approval.target == nil { Text(tool.detail) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: model.isLocal ? "desktopcomputer" : "cloud").accessibilityHidden(true)
                Text(verbatim: "对话模型 · \(model.label) · \(model.name) · \(model.address)")
            }
            .foregroundStyle(.secondary)
            if let preview = approval.preview {
                Text("本次请求将包含以下全部工具结果。选择「不发送」会停止本轮回答，已提交的操作不受影响。")
                Text(verbatim: preview).font(.callout.monospaced())
                    .padding(AppTokens.inlineGap).frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusControl))
                    .accessibilityIdentifier("aiChat.approval.preview")
            } else {
                if tool != .openBitwarden && store.service?.settings.chatPermissions.mode == .ask {
                    Text("发送结果给对话模型前，会另行请你确认。").foregroundStyle(.secondary)
                }
                if let error = approval.targetError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    @ViewBuilder private var targetPicker: some View {
        switch tool.resource {
        case .none: EmptyView()
        case .zip, .app:
            Button((approval.target == nil ? "选择" : "更换") + tool.resource.rawValue + "…",
                   systemImage: tool.resource == .zip ? "doc.zipper" : "app", action: chooseFile)
                .disabled(loadingFile || filePanel != nil)
                .accessibilityIdentifier("aiChat.approval.target")
            if loadingFile { ProgressView().controlSize(.small) }
        case .task, .server, .environment, .sync, .archive, .transfer, .favorite:
            let name = tool.resource.rawValue
            Button((approval.target == nil ? "选择" : "更换") + name + "…", systemImage: "list.bullet") {
                guard current else { return }
                approval.target = nil
                approval.choices = nil
                approval.targetError = nil
                showingChoices = true
            }
            .accessibilityIdentifier("aiChat.approval.target")
            .popover(isPresented: $showingChoices) {
                choices(name).task(id: refreshID) { await store.loadTargets(for: approval, in: chat) }
            }
        }
    }

    private func choices(_ name: String) -> some View {
        let targets = approval.choices ?? []
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Text("选择\(name)").font(.headline)
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") { refreshID = UUID() }
                    .buttonStyle(.link).accessibilityIdentifier("aiChat.approval.refresh")
            }
            if let error = approval.targetError {
                Text(error).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("前往\(tool.destination.title)") {
                    showingChoices = false
                    openDestination(tool.destination)
                }.buttonStyle(.link)
            } else if approval.choices == nil {
                ProgressView("正在载入…").controlSize(.small)
            } else if !targets.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(targets.indices, id: \.self) { index in
                            let target = targets[index]
                            Button {
                                guard current, approval.choices?.contains(target) == true else { return }
                                approval.target = target
                                if approval.selectionOnly { store.respond(to: approval, in: chat, allow: true) }
                                showingChoices = false
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: target.title).fontWeight(.medium)
                                    Text(verbatim: target.detail).foregroundStyle(.secondary).truncationMode(.middle)
                                }
                                .lineLimit(1).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusControl))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).accessibilityIdentifier("aiChat.approval.target.\(index)")
                        }
                    }
                }
                .frame(height: CGFloat(min(targets.count, 5)) * 56)
            }
        }
        .padding(AppTokens.cardPadding).frame(width: 340)
    }

    private func chooseFile() {
        guard current, filePanel == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = tool.resource == .zip ? [.zip] : [.applicationBundle]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = "选择"
        panel.message = tool.resource == .app ? "选择应用，返回对话后再确认读取其语言。" : "仅选择文件，返回对话后再确认\(tool.isOperation ? "创建副本" : "读取清单")。"
        filePanel = panel
        panel.begin { response in
            filePanel = nil
            guard current, response == .OK, let url = panel.url else { return }
            loadingFile = true
            Task {
                if tool.resource == .app { await store.selectApplication(url, for: approval, in: chat) }
                else { await store.selectZIP(url, for: approval, in: chat) }
                loadingFile = false
            }
        }
    }
}

struct AIChatToolHistory: View {
    @Environment(\.openDestination) private var openDestination
    let records: [AIChatToolRecord]
    let files: [UUID: URL]
    let chat: AIChatSession
    let replySequence: Int
    let store: AIChatStore
    @State private var expanded = false

    var body: some View {
        let canCollapse = store.service?.settings.chatPermissions.mode == .automatic && records.allSatisfy {
            $0.tool != .openBitwarden && $0.state == .completed && files[$0.id] == nil
        }
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            if canCollapse || canUndo {
                HStack(spacing: AppTokens.rowGap) {
                    if canCollapse {
                        Button {
                            expanded.toggle()
                        } label: {
                            Label(expanded ? "收起详情" : "查看详情", systemImage: expanded ? "chevron.down" : "chevron.right")
                        }.buttonStyle(.link).accessibilityIdentifier("aiChat.tools.details")
                        Text(records.count == 1 ? records[0].tool.title + "完成" : "已完成 \(records.count) 项操作")
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    if canUndo, let undo = chat.configUndo {
                        Button("撤销", systemImage: "arrow.uturn.backward") { store.undoConfiguration(undo.recordID, in: chat) }
                            .buttonStyle(.link).disabled(chat.info.isGenerating)
                            .help("恢复最近一次修改的 \(undo.changes.count) 项常规配置，跳过后来更改的值")
                            .accessibilityIdentifier("aiChat.tools.undo")
                    }
                }.font(.callout)
            }
            if !canCollapse || expanded { history }
            if canCollapse && !expanded {
                ForEach(records) { record in
                    if let detail = chat.localResults[record.id] {
                        Text(verbatim: detail).font(.callout).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private var canUndo: Bool {
        guard let id = chat.configUndo?.recordID else { return false }
        return records.contains { $0.id == id }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            ForEach(records) { record in
                if record.id != records.first?.id { Divider() }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: AppTokens.inlineGap) {
                        if record.tool == .openBitwarden {
                            Label(record.tool.title, systemImage: "lock.shield.fill").fontWeight(.medium)
                            if record.state == .completed, let site = chat.bitwardenSite(forReply: replySequence) {
                                Button("重新查询「\(site)」") {
                                    let inline = chat.messages.last?.toolRecords?.last?.id == record.id
                                    chat.bitwardenLookup = BitwardenChatLookup(query: site, recordID: inline ? record.id : nil)
                                }
                                .buttonStyle(.link).lineLimit(1).disabled(chat.info.isGenerating)
                                .accessibilityIdentifier("aiChat.bitwarden.repeat")
                            }
                        } else {
                            Button {
                                openDestination(record.tool.destination)
                            } label: {
                                Label(record.tool.title, systemImage: record.tool.destination.systemImage).fontWeight(.medium)
                            }
                            .buttonStyle(.link).help("前往\(record.tool.destination.title)")
                        }
                        if record.tool == .openBitwarden && record.state == .completed {
                            AppStatusBadge("仅本机", severity: .neutral, symbol: "lock")
                        } else {
                            AppStatusBadge(record.state.title, severity: severity(record.state))
                        }
                        Spacer(minLength: 0)
                        Text(record.date, style: .time).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                            .help(record.date.formatted(date: .abbreviated, time: .standard))
                    }
                    if let summary = record.summary {
                        Text(verbatim: summary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    if let detail = chat.localResults[record.id] {
                        Text(verbatim: detail).textSelection(.enabled)
                    }
                    if record.sharing != nil || files[record.id] != nil {
                        HStack(spacing: AppTokens.rowGap) {
                            if let sharing = record.sharing {
                                switch sharing {
                                case .pending:
                                    if chat.approval?.preview != nil { Label("等待确认是否发送", systemImage: "clock") }
                                case .permitted:
                                    Label(record.state == .failed ? "已允许发送失败摘要" : "已允许本次发送", systemImage: "checkmark.circle")
                                case .withheld: Label("未向对话模型发送摘要", systemImage: "lock")
                                }
                            }
                            if let file = files[record.id] {
                                Button("在访达中显示副本", systemImage: "folder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([file])
                                }.buttonStyle(.link).accessibilityIdentifier("aiChat.tool.reveal")
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.callout).padding(AppTokens.rowGap)
        .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusCard))
    }

    private func severity(_ state: AIChatToolRecord.State) -> AppSeverity {
        switch state {
        case .completed: .success
        case .waiting: .pending
        case .running: .inProgress
        case .submitted: .info
        case .interrupted: .warning
        case .failed: .error
        case .cancelled, .denied: .neutral
        }
    }
}
