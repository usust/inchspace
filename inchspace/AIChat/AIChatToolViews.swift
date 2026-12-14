import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AIChatModeMenu: View {
    let chat: AIChatSession
    let insertExample: (String) -> Void

    var body: some View {
        Menu {
            Picker("对话模式", selection: Binding(get: { chat.mode }, set: { mode in
                guard !chat.info.isGenerating else { return }
                chat.mode = mode
                chat.inputError = nil
            })) {
                ForEach(AIChatMode.allCases, id: \.self) { mode in
                    Label(mode.rawValue, systemImage: mode.symbol).tag(mode)
                }
            }.pickerStyle(.inline)
            if chat.mode != .chat {
                Divider()
                Menu("可申请的工具", systemImage: "slider.horizontal.3") {
                    Button("全部启用") { setTools(options, enabled: true) }
                    Button("全部停用") { setTools(options, enabled: false) }
                    Divider()
                    ForEach(modules, id: \.self) { module in
                        let tools = options.filter { $0.destination == module }
                        let count = tools.filter { !chat.disabledTools.contains($0) }.count
                        Menu("\(module.title)  \(count)/\(tools.count)", systemImage: module.systemImage) {
                            Button("仅启用此模块") { chat.enableOnly(module) }
                            if tools.count > 1 {
                                Button(count == tools.count ? "停用此模块" : "启用此模块") {
                                    setTools(tools, enabled: count != tools.count)
                                }
                            }
                            Divider()
                            toggles(tools, operations: false)
                            toggles(tools, operations: true)
                        }
                    }
                }
                Menu("插入工具示例", systemImage: "text.badge.plus") {
                    ForEach(modules, id: \.self) { module in
                        let tools = chat.availableTools.filter { $0.destination == module }
                        if !tools.isEmpty {
                            Menu(module.title, systemImage: module.systemImage) {
                                ForEach(tools, id: \.self) { tool in
                                    Button(tool.title) { insertExample(tool.example) }
                                }
                            }
                        }
                    }
                }
                Text("仅用于此对话，每次调用都需要确认")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: chat.mode.symbol).foregroundStyle(chat.mode == .chat ? Color.secondary : .accentColor)
                Text(chat.mode == .chat ? chat.mode.rawValue : "\(chat.mode.rawValue) · \(chat.availableTools.count)")
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .font(.callout).padding(.horizontal, 6).frame(height: 28).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(chat.info.isGenerating)
        .accessibilityIdentifier("aiChat.mode").accessibilityLabel("对话模式")
        .accessibilityValue(chat.mode == .chat ? chat.mode.rawValue : "\(chat.mode.rawValue)，\(chat.availableTools.count) 项工具")
        .help(chat.mode == .chat ? "切换到只读助手或智能助手来使用应用工具" : "已启用 \(chat.availableTools.count) 项工具，每次调用都需要确认")
    }

    private var options: [AIChatTool] { AIChatTool.allCases.filter(chat.mode.allows) }
    private var modules: [SidebarDestination] {
        let destinations = Set(options.map(\.destination))
        return ([.fileSync, .autoArchive, .developer] + SidebarDestination.allCases.filter {
            ![.fileSync, .autoArchive, .developer].contains($0)
        }).filter(destinations.contains)
    }

    private func setTools(_ tools: [AIChatTool], enabled: Bool) {
        guard !chat.info.isGenerating else { return }
        if enabled { chat.disabledTools.subtract(tools) } else { chat.disabledTools.formUnion(tools) }
        chat.inputError = nil
    }

    @ViewBuilder private func toggles(_ tools: [AIChatTool], operations: Bool) -> some View {
        let items = tools.filter { $0.isOperation == operations }
        if !items.isEmpty {
            Section(operations ? "执行操作" : "只读查询") {
                ForEach(items, id: \.self) { tool in
                    Toggle(tool.title, isOn: Binding(get: { !chat.disabledTools.contains(tool) }, set: { enabled in
                        setTools([tool], enabled: enabled)
                    }))
                    .accessibilityIdentifier("aiChat.tool.\(tool.rawValue)")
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
        return tool.isOperation ? "本次执行" : "本次读取"
    }

    var body: some View {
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
        .font(.callout).padding(AppTokens.rowGap)
        .background(AppTokens.surfaceCard, in: .rect(cornerRadius: AppTokens.radiusPanel))
        .overlay {
            RoundedRectangle(cornerRadius: AppTokens.radiusPanel).strokeBorder(AppTokens.separator).allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("aiChat.approval")
        .onAppear { AccessibilityNotification.Announcement("等待确认，\(title)").post() }
        // A second click belongs to the preceding decision, even when the next card appears in the same place.
        .task(id: approval.id) {
            ready = false
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            ready = true
        }
        .onDisappear { filePanel?.cancel(nil) }
    }

    private var details: some View {
        let model = approval.model
        return VStack(alignment: .leading, spacing: 5) {
            if !sharing {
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
                Text("发送结果给对话模型前，会另行请你确认。").foregroundStyle(.secondary)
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

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            ForEach(records) { record in
                if record.id != records.first?.id { Divider() }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: AppTokens.inlineGap) {
                        Button {
                            openDestination(record.tool.destination)
                        } label: {
                            Label(record.tool.title, systemImage: record.tool.destination.systemImage).fontWeight(.medium)
                        }
                        .buttonStyle(.link).help("前往\(record.tool.destination.title)")
                        AppStatusBadge(record.state.title, severity: severity(record.state))
                        Spacer(minLength: 0)
                        Text(record.date, style: .time).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                            .help(record.date.formatted(date: .abbreviated, time: .standard))
                    }
                    if let summary = record.summary {
                        Text(verbatim: summary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    if record.sharing != nil || files[record.id] != nil {
                        HStack(spacing: AppTokens.rowGap) {
                            if let sharing = record.sharing {
                                switch sharing {
                                case .pending: Label("等待确认是否发送", systemImage: "clock")
                                case .permitted: Label("已允许本次发送", systemImage: "checkmark.circle")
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
