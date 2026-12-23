import SwiftUI

struct ArchiveView: WorkspacePage {
    @ObservedObject var model: ArchiveViewModel
    @ObservedObject var aiSettings: TerminalAISettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var pageContent: some View {
        ZStack {
            switch model.screen {
            case .loading:
                ArchiveLoadingView(model: model)
                    .appWindowToolbar(.autoArchive, subtitle: model.loadError == nil ? "正在载入归档记录" : "无法载入归档记录") { EmptyView() }
            case .onboarding:
                ArchiveOnboardingView(model: model)
                    .transition(.opacity)
            case .dashboard:
                AppPage(.browser) { ArchiveWorkbenchView(model: model) }
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : AppMotion.transition, value: model.screen)
        .task {
            model.attach(settings: aiSettings)
            await model.bootstrap()
        }
    }
}

private struct ArchiveLoadingView: View {
    @ObservedObject var model: ArchiveViewModel

    var body: some View {
        VStack(spacing: AppTokens.cardPadding) {
            OverviewToolIcon(.autoArchive, size: 62)
            if let error = model.loadError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("重新载入") { Task { await model.bootstrap() } }.buttonStyle(.borderedProminent)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("正在载入归档记录")
            }
        }
        .padding(32)
        .frame(maxWidth: 420)
    }
}

// MARK: - First-run guide

private struct ArchiveOnboardingView: View {
    @ObservedObject var model: ArchiveViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var watching = true
    @State private var editsExclusions = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.compactMargin) {
                HStack {
                    OverviewToolIcon(.autoArchive, size: 58)
                    Spacer()
                    StepDots(current: model.onboardingStep == .privacy ? 1 : 0, count: 2)
                }
                if model.onboardingStep == .privacy { privacy } else { folder }
            }
            .padding(AppTokens.pageMargin)
            .frame(maxWidth: AppTokens.sheetStandard)
            .appSurface(cornerRadius: AppTokens.radiusPanel)
            .frame(maxWidth: .infinity)
            .padding(AppTokens.pageMargin)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .appWindowToolbar(.autoArchive, subtitle: model.onboardingStep == .privacy ? "确认整理方式" : "设置归档文件夹") { EmptyView() }
        .animation(reduceMotion ? nil : AppMotion.transition, value: model.onboardingStep)
        .sheet(isPresented: $editsExclusions) { ArchiveExclusionSheet(model: model) }
    }

    private var folder: some View {
        VStack(alignment: .leading, spacing: AppTokens.pageMargin) {
            CardHeader(title: "选择要整理的文件夹",
                       subtitle: "比如“下载”或“文档”。文件只会在这个文件夹内部移动。")
            Button("选择文件夹…", systemImage: "folder.badge.plus") {
                if model.onboardingStep == .welcome { model.advanceOnboarding() }
                model.chooseFolder()
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            if case .failed(let message) = model.activity {
                Text(message).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center)
            }
        }
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: AppTokens.pageMargin) {
            CardHeader(title: "由 AI 来整理", subtitle: ArchiveViewModel.dataNotice)
            if let disclosure = model.archiveModelDisclosure {
                Text(verbatim: disclosure).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(ArchiveViewModel.changesNotice)
                .font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                Picker("整理方式", selection: $watching) {
                    Text("持续监视").tag(true)
                    Text("仅整理一次").tag(false)
                }.pickerStyle(.segmented)
                Text(watching ? "完成后继续监视文件夹，出现新文件时自动整理。" : "处理完这次的文件后停止，以后可手动整理。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let folder = model.workspace {
                HStack {
                    Label(folder.url.path, systemImage: "folder")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(folder.url.path)
                    Spacer()
                    Button("排除规则 (\(model.state.configuration.exclusionCount))…") { editsExclusions = true }
                }
            }
            if case .failed(let message) = model.activity { AppBanner(message, severity: .error) }
            VStack(spacing: 12) {
                if model.workspaceScope == nil {
                    Button("重新选择文件夹…", action: model.chooseFolder)
                } else if model.isModelConfigured {
                    Button { model.finishOnboarding(watching: watching) } label: { Text("同意并开始整理").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                } else {
                    Button { model.openModelSettings() } label: { Text("先配置 AI 模型").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
                Button { model.browseOnly() } label: { Text("稍后配置，仅浏览").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).controlSize(.large)
                Text("仅浏览不会启用监视、整理文件或向模型发送资料。").font(.callout).foregroundStyle(.secondary)
            }.disabled(model.changingWorkspace)
        }
    }
}

// MARK: - Workbench

enum ArchiveWorkbenchLayout {
    static let tableColumnMinimums: [CGFloat] = [115, 104, 48, 58, 120]
    static let browserMinimumWidth = tableColumnMinimums.reduce(0, +) + 80
    static let sideWidth = AppTokens.inspectorWidth
    static let wideMinimumWidth = AppTokens.inspectorBreakpoint
    static func isWide(width: CGFloat) -> Bool { width >= wideMinimumWidth }
}

struct ArchiveWorkbenchView: View {
    @ObservedObject var model: ArchiveViewModel
    @State private var confirmsReorganize = false
    @State private var editsConvention = false
    @State private var editsExclusions = false
    @State private var activation: Activation?
    private struct Activation: Identifiable {
        let id = UUID()
        let watching: Bool
        let provider: String
        let scope: ArchiveWorkspaceScope
    }
    @SceneStorage("archive.inspector") private var wideInspector = true
    @State private var searchRequest = 0
    @State private var compactInspector = false
    @State private var isWide = true
    @SceneStorage("archive.search") private var savedSearch = ""
    @SceneStorage("archive.filter") private var savedFilter = ArchiveEntryFilter.all
    @SceneSelection<String>("archive.path") private var savedPaths
    @SceneStorage("archive.workspace") private var savedWorkspace = ""

    var body: some View {
        GeometryReader { proxy in
            let wide = ArchiveWorkbenchLayout.isWide(width: proxy.size.width)
            VStack(spacing: 0) {
                messages
                ArchiveBrowserPanel(model: model, searchRequest: searchRequest)
                    .appInspector(isPresented: wide ? $wideInspector : .constant(false), storageKey: "archive.inspectorWidth", selectionKey: model.selectedPaths,
                                  minLeading: ArchiveWorkbenchLayout.browserMinimumWidth) {
                        ArchiveSideColumn(model: model)
                    }
            }
            .onChange(of: wide, initial: true) { _, value in
                isWide = value
                if value { compactInspector = false }
            }
        }
        .onChange(of: model.workspace?.url.path, initial: true) { _, root in
            guard let root else { return }
            if savedWorkspace == root {
                model.filter = savedFilter
                model.searchText = savedSearch
                model.selectedPaths = savedPaths
            } else {
                savedWorkspace = root
                savedFilter = model.filter
                savedSearch = model.searchText
                savedPaths = []
            }
        }
        .onChange(of: model.filter) { _, value in savedFilter = value }
        .onChange(of: model.searchText) { _, value in savedSearch = value }
        .onChange(of: model.selectedPaths) { _, value in savedPaths = value }
        .appWindowToolbar(.autoArchive, subtitle: subtitle) { toolbarActions }
        .preference(key: WorkspaceEditorPresented.self, value: model.isReviewingBatch)
        .appCommands {
            if !model.isReviewingBatch {
                if !model.selectedPaths.isEmpty {
                    AppCommand("在访达中显示 \(model.selectedPaths.count) 项") { model.revealSelection(model.selectedPaths) }
                    if model.selectedItems.contains(where: { $0.entry.flatMap(model.undoableOperation(for:)) != nil }) {
                        AppCommand("撤销所选 \(model.selectedPaths.count) 项的整理…") { model.request(.undo, paths: model.selectedPaths) }
                    }
                    if model.selectedItems.contains(where: { $0.status == .failed }) {
                        AppCommand("重试所选失败文件…") { model.request(.retry, paths: model.selectedPaths) }
                    }
                    if model.selectedItems.contains(where: { !$0.isDirectory && $0.status != .completed && $0.status != .skipped }) {
                        AppCommand("标记所选 \(model.selectedPaths.count) 项跳过…") { model.request(.skip, paths: model.selectedPaths) }
                    }
                }
                if model.isRunning || canActivate {
                    AppCommand(model.isRunning ? "停止本次整理" : "开始整理", action: runOrStop)
                }
                AppCommand("搜索文件", key: "f", action: { searchRequest += 1 })
                AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option], action: toggleInspector)
                if canToggleWatching { AppCommand(model.isWatching ? "暂停监视" : "恢复监视", action: toggleWatching) }
                AppCommand("整理规范", action: { if !model.isRunning { editsConvention = true } })
                if model.canInspectWorkspace { AppCommand("排除规则…") { editsExclusions = true } }
                AppCommand("模型设置", action: model.openModelSettings)
                if model.canInspectWorkspace && model.canOrganize { AppCommand("重新整理全部…", action: { confirmsReorganize = true }) }
                if let folder = model.workspace { AppCommand("在访达中显示文件夹", action: { model.reveal(folder.url) }) }
                AppCommand("更换文件夹", action: model.chooseFolder)
            }
        }
        .sheet(isPresented: $compactInspector) {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("关闭检查器", systemImage: "xmark") { compactInspector = false }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("关闭检查器").keyboardShortcut(.cancelAction)
                }.padding(AppTokens.rowGap)
                ArchiveSideColumn(model: model)
            }
            .frame(width: AppTokens.sheetCompact, height: 460)
        }
        .confirmationDialog("\(model.pendingAction?.action.title ?? "文件操作") · \(model.pendingAction?.rows.count ?? 0) 项？", isPresented: Binding(get: { model.pendingAction != nil }, set: { if !$0 { model.pendingAction = nil } }), titleVisibility: .visible, presenting: model.pendingAction) { request in
            Button(request.action.title) { model.apply(request) }
            Button("取消", role: .cancel) {}
        } message: { request in Text(AppBatchConfirmation.message(names: request.rows.map(\.name), consequence: request.action.consequence)) }
        .sheet(isPresented: $editsConvention) { ArchiveConventionSheet(model: model) }
        .sheet(isPresented: $editsExclusions) { ArchiveExclusionSheet(model: model) }
        .confirmationDialog("授权 AI 整理此文件夹？", isPresented: Binding(get: { activation != nil }, set: { if !$0 { activation = nil } }), titleVisibility: .visible, presenting: activation) { request in
            Button(request.watching ? "同意并持续监视" : "同意并整理一次") {
                guard request.provider == model.archiveModelDisclosure, request.scope == model.workspaceScope else { return }
                model.finishOnboarding(watching: request.watching)
            }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text("\(model.workspace?.url.path ?? "")\n\(request.provider)\n\(ArchiveViewModel.dataNotice)\n\(ArchiveViewModel.changesNotice)\n\(request.watching ? "会立即整理并持续监视新文件。" : "本次完成后保持暂停。")")
        }
        .confirmationDialog("重新整理全部文件？", isPresented: $confirmsReorganize, titleVisibility: .visible) {
            Button("重新整理全部") { Task { await model.reorganizeEverything() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清空所有文件的处理记录，下次运行重新识别每个文件。已经整理好的文件可能再次被移动或改名。")
        }
    }

    private var subtitle: String {
        guard let folder = model.workspace else { return "" }
        let path = folder.url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        if let name = model.modelName { return "\(path) · \(name)" }
        return path
    }

    private func toggleInspector() { if isWide { wideInspector.toggle() } else { compactInspector.toggle() } }

    private var canActivate: Bool { model.canInspectWorkspace && model.isModelConfigured && model.workspaceScope != nil }
    private var canToggleWatching: Bool { !model.changingWorkspace && (model.isWatching || canActivate) }

    @ViewBuilder private var toolbarActions: some View {
        Button {
            toggleWatching()
        } label: {
            Label(model.isWatching ? "监视中" : "已暂停", systemImage: model.isWatching ? "eye" : "pause.circle")
        }
        .labelStyle(.titleAndIcon)
        .disabled(!canToggleWatching)
        .help(model.isWatching ? "暂停监视，保留本次整理" : "恢复监视并开始整理")
        .accessibilityLabel(model.isWatching ? "监视中，点按暂停监视" : "已暂停，点按恢复监视并开始整理")
        Button("检查器", systemImage: "sidebar.right", action: toggleInspector)
            .help("显示或隐藏归档检查器")
        Menu {
            Button("排除规则 (\(model.state.configuration.exclusionCount))…", systemImage: "line.3.horizontal.decrease.circle") { editsExclusions = true }
                .disabled(!model.canInspectWorkspace)
            Button("整理规范", systemImage: "list.bullet.rectangle") { editsConvention = true }
                .disabled(model.isRunning)
            Button("模型设置", systemImage: "cpu") { model.openModelSettings() }
            Divider()
            if let folder = model.workspace {
                Button("在访达中显示", systemImage: "folder") { model.reveal(folder.url) }
            }
            Button("更换文件夹…", systemImage: "folder.badge.gearshape") { model.chooseFolder() }
                .disabled(!model.canInspectWorkspace)
            Divider()
            Button("重新整理全部…", systemImage: "arrow.counterclockwise") { confirmsReorganize = true }
                .disabled(!model.canInspectWorkspace || !model.canOrganize)
        } label: { Label("归档选项", systemImage: "ellipsis") }
        .menuStyle(.button)
        Button(model.isRunning ? "停止本次整理" : "开始整理", systemImage: model.isRunning ? "stop.fill" : "play.fill", action: runOrStop)
            .appPrimaryToolbarAction()
            .disabled(!model.isRunning && !canActivate)
            .help(model.isRunning ? "停止本次整理" : model.isModelConfigured ? "整理工作区文件" : "先配置 AI 模型即可开始整理")
    }
    private func runOrStop() {
        if model.isRunning { model.cancelRun() }
        else { model.dismissFailure(); activate(watching: false) }
    }

    private func toggleWatching() {
        guard canToggleWatching else { return }
        if model.isWatching { model.setWatching(false) } else { activate(watching: true) }
    }

    private func activate(watching: Bool) {
        guard canActivate, let scope = model.workspaceScope, let provider = model.archiveModelDisclosure else { return }
        if !model.hasArchiveConsent { activation = Activation(watching: watching, provider: provider, scope: scope) }
        else if watching { model.setWatching(true) } else { model.organize() }
    }

    @ViewBuilder private var messages: some View {
        if model.workspace != nil && model.workspaceScope == nil {
            AppBanner("目录授权不可用，已暂停整理。", severity: .warning, actionTitle: "重新选择", retry: model.chooseFolder)
        } else if !model.isModelConfigured {
            AppBanner("仅浏览 · 配置模型并确认授权后即可整理。", severity: .info, actionTitle: "配置模型", retry: model.openModelSettings)
                .padding(.horizontal, AppTokens.rowGap).padding(.top, AppTokens.inlineGap)
        } else if !model.hasArchiveConsent {
            AppBanner("仅浏览 · 开始整理或监视时会先请你确认授权。", severity: .info, actionTitle: "排除规则", retry: { editsExclusions = true })
        }
        switch model.activity {
        case .working(let message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message).font(.caption)
                ArchiveRunProgressBar(progress: model.progress, detail: model.progressDetail, startedAt: model.runStartedAt)
            }.padding(.horizontal, AppTokens.rowGap)
        case .failed(let message):
            AppBanner(message, severity: .error, actionTitle: "关闭", retry: model.dismissFailure)
        case .idle:
            if let notice = model.conventionNotice { AppBanner(notice, severity: .warning) }
        }
    }
}

private struct ArchiveFileStatusStyle {
    let title: String
    let symbol: String
    let color: Color

    init(_ status: ArchiveFileActivity.Status) {
        switch status {
        case .queued: (title, symbol, color) = ("等待中", "clock", .orange)
        case .processing: (title, symbol, color) = ("处理中", "circle.dotted", .accentColor)
        case .completed: (title, symbol, color) = ("已完成", "checkmark.circle.fill", .green)
        case .unplaced: (title, symbol, color) = ("未归位", "questionmark.folder.fill", .orange)
        case .skipped: (title, symbol, color) = ("已跳过", "arrow.uturn.right.circle.fill", .secondary)
        case .failed: (title, symbol, color) = ("失败", "xmark.octagon.fill", .red)
        }
    }
}

// MARK: - Side column: details and history

private struct ArchiveSideColumn: View {
    @ObservedObject var model: ArchiveViewModel

    var body: some View {
        Form {
            if model.selectedPaths.count > 1 {
                let groups = Dictionary(grouping: model.selectedItems, by: { ArchiveItemStatus($0).title })
                Section("整理状态") {
                    ForEach(groups.keys.sorted(), id: \.self) { status in LabeledContent(status, value: "\(groups[status]?.count ?? 0) 项") }
                }
            } else if let entry = model.selectedEntry { details(entry) }
            else if let item = model.selectedItem { basics(item) }
            else { ArchiveConsistencyView(model: model) }
            if model.selectedPaths.count < 2 { ArchiveHistoryPanel(model: model) }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Text(model.selectedPaths.count > 1 ? "已选择 \(model.selectedPaths.count) 项" : (model.selectedEntry?.name ?? model.selectedItem?.name ?? "工作区摘要"))
                    .font(.headline).lineLimit(1).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                Spacer()
                if !model.selectedPaths.isEmpty {
                    Button("显示工作区摘要", systemImage: "house") { model.selectedPath = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("显示工作区摘要")
                }
            }
            .padding(.horizontal, AppTokens.cardPadding).padding(.vertical, AppTokens.inlineGap)
            .background(.background)
        }
    }

    @ViewBuilder private func details(_ entry: ArchiveFileEntry) -> some View {
        let style = ArchiveFileStatusStyle(entry.status)
        Section("基本信息") {
            LabeledContent("位置", value: entry.folder.isEmpty ? "工作区根目录" : entry.folder)
            LabeledContent("整理状态") { Label(style.title, systemImage: style.symbol).foregroundStyle(style.color) }
            if let record = entry.record {
                if let created = record.createdAt { LabeledContent("创建时间") { AppTableDate(date: created) } }
                LabeledContent("修改时间") { AppTableDate(date: record.modifiedAt) }
                LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: record.size, countStyle: .file))
                if !record.topic.isEmpty { LabeledContent("主题", value: record.topic) }
                LabeledContent("处理时间") { AppTableDate(date: record.processedAt) }
            }
        }
        if let summary = entry.record?.summary, !summary.isEmpty {
            Section("AI 摘要") { Text(summary).textSelection(.enabled) }
        }
        if let record = entry.record {
            Section("这次的改动") {
                VStack(alignment: .leading, spacing: 8) {
                    switch entry.change {
                    case .none:
                        Text(entry.status == .completed ? "位置和名称都没有变化" : (entry.detail ?? "没有改动")).font(.callout).foregroundStyle(.secondary)
                    case .renamed(let from, let to):
                        changeLine("名称", from: from, to: to)
                    case .moved(let from, let to):
                        changeLine("位置", from: from.isEmpty ? "工作区根目录" : from, to: to.isEmpty ? "工作区根目录" : to)
                    case .movedAndRenamed(let fromFolder, let toFolder, let fromName, let toName):
                        changeLine("位置", from: fromFolder.isEmpty ? "工作区根目录" : fromFolder, to: toFolder.isEmpty ? "工作区根目录" : toFolder)
                        changeLine("名称", from: fromName, to: toName)
                    }
                    if !record.reason.isEmpty {
                        Text("依据：" + record.reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let suggestion = record.suggestedName, !record.wasRenamed {
                        Text("模型建议的名称（未采用）：" + suggestion).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }
        } else if let detail = entry.detail {
            Section("状态") { Text(detail).font(.callout).foregroundStyle(entry.status == .failed ? .red : .secondary).textSelection(.enabled) }
        }
        Section("操作") {
            Button("在访达中显示", systemImage: "folder") { model.reveal(URL(fileURLWithPath: entry.path)) }
                .disabled(!model.fileExists(entry))
            if model.undoableOperation(for: entry) != nil {
                Button("撤销此文件", systemImage: "arrow.uturn.backward") { Task { await model.undoFile(entry) } }
                    .disabled(!model.canInspectWorkspace)
                    .help("把这个文件放回原来的位置和名称")
            }
        }
    }

    @ViewBuilder private func basics(_ item: ArchiveBrowserItem) -> some View {
        let status = ArchiveItemStatus(item)
        Section("基本信息") {
            LabeledContent("位置", value: item.folder.isEmpty ? "工作区根目录" : item.folder)
            LabeledContent("种类", value: item.kind)
            if !item.isDirectory, let size = item.size {
                LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
            if let modified = item.modified { LabeledContent("修改时间") { AppTableDate(date: modified) } }
        }
        Section("整理状态") {
            Label(status.title, systemImage: status.badge).foregroundStyle(status.color)
            if item.isDirectory, let summary = item.stats?.summary, !summary.isEmpty { Text(summary) }
            else if !item.isDirectory { Text("下次整理时处理此文件。").foregroundStyle(.secondary) }
        }
        Section("操作") {
            if item.isDirectory { Button("打开文件夹", systemImage: "folder") { model.open(item) } }
            Button("在访达中显示", systemImage: "folder") { model.reveal(item.url) }
        }
    }

    private func changeLine(_ label: String, from: String, to: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(from).font(.callout).foregroundStyle(.secondary).strikethrough().textSelection(.enabled)
            Text("→ " + to).font(.callout.weight(.medium)).textSelection(.enabled)
        }
    }


}

private struct ArchiveHistoryPanel: View {
    @ObservedObject var model: ArchiveViewModel
    @State private var request: ArchiveBatchUndoRequest?

    var body: some View {
        Section("整理记录") {
            if model.batches.isEmpty {
                Text("暂无可撤销的批次").foregroundStyle(.secondary)
            } else {
                ForEach(model.batches) { batch in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            AppTableDate(date: batch.createdAt)
                            Spacer(minLength: 4)
                            if batch.issue != nil {
                                AppStatusBadge("无法撤销", severity: .warning).fixedSize()
                            } else {
                                Button("核对整批…") {
                                    guard request == nil, let review = model.reviewBatch(batch) else { return }
                                    request = review
                                }
                                .disabled(!model.canInspectWorkspace || model.workspaceScope == nil)
                                .fixedSize().help("核对整个批次，不受当前选择或搜索限制")
                            }
                        }
                        Text(batch.issue ?? detail(batch)).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .sheet(item: .constant(request), onDismiss: { [displayed = request] in
            if let displayed { cancel(displayed) }
        }) { value in
            ArchiveBatchUndoReviewView(model: model, request: value, confirm: {
                guard request?.id == value.id, model.canConfirmBatch(value) else { return }
                request = nil
                Task { await model.confirmBatch(value) }
            }, cancel: { cancel(value) })
        }
        .onDisappear { if let request { cancel(request) } }
    }

    private func cancel(_ value: ArchiveBatchUndoRequest) {
        guard request?.id == value.id else { return }
        request = nil
        model.cancelBatchReview(value)
    }

    private func detail(_ batch: ArchiveBatchUndo) -> String {
        let files = batch.actions.reduce(into: 0) { count, action in
            if case .file = action { count += 1 }
        }
        let folders = batch.actions.count - files
        var parts: [String] = []
        if files > 0 { parts.append("\(files) 个文件") }
        if folders > 0 { parts.append("\(folders) 个文件夹") }
        if batch.alreadyUndone > 0 { parts.append("已撤销 \(batch.alreadyUndone) 项") }
        if batch.skipped > 0 { parts.append("跳过 \(batch.skipped) 项") }
        return parts.isEmpty ? "没有可撤销的更改" : parts.joined(separator: "，")
    }
}

// MARK: - Convention

/// Shown in the details column while nothing is selected: the convention in effect and what the last consistency
/// check found.
private struct ArchiveConsistencyView: View {
    @ObservedObject var model: ArchiveViewModel

    var body: some View {
        Section("整理规范") {
            Text(model.convention.summary).fixedSize(horizontal: false, vertical: true)
        }
        Section("一致性自检") {
            if let report = model.state.consistency {
                Label(report.summary, systemImage: report.isClean ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(report.isClean ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(report.issues.prefix(8)) { issue in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(issue.path).font(.caption.weight(.medium)).textSelection(.enabled)
                        Text(issue.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if report.issues.count + report.omittedFileIssues > 8 {
                    Text("还有 \(report.issues.count + report.omittedFileIssues - 8) 项").font(.caption).foregroundStyle(.secondary)
                }
                Text("检查于 " + report.checkedAt.formatted(.relative(presentation: .named))).font(.caption2).foregroundStyle(.tertiary)
            } else {
                Text("整理完成后会自动检查目录与命名是否符合规范").font(.callout).foregroundStyle(.secondary)
            }
        }
        if let audit = model.state.audit, audit.status == .failed {
            Section("结构审计") {
                Label("结构审计未完成：\(audit.message ?? "模型没有回应")", systemImage: "exclamationmark.octagon")
                    .foregroundStyle(.red)
            }
        }
    }
}

/// The user's preference in plain words, read as overrides of the convention. Only what the convention offers is
/// taken from it; the parsed result is shown before saving.
private struct ArchiveConventionSheet: View {
    @ObservedObject var model: ArchiveViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AppFeatureTitle("整理规范")
            Text("所有整理步骤都遵循同一套目录与命名规范。可以用一句话调整：类别名用中文或英文、文件名中的词用 - 还是空格连接、按类别还是按项目整理、混合文件夹的阈值，或某个类别的名称（如“图片叫相册”）。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 85, idealHeight: 105, maxHeight: 150)
                .padding(12)
                .appSurface(cornerRadius: AppTokens.radiusControl)
                .accessibilityLabel("目录与命名偏好")
            VStack(alignment: .leading, spacing: 4) {
                Text("将采用").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(ArchiveConvention.parse(preference: draft).summary).font(.callout)
            }
            HStack {
                Button("恢复默认") { draft = ArchiveConvention.defaultPreference }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(model.canOrganize ? "保存并重新审计" : "保存规范") {
                    Task { await model.setPreference(draft) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(minWidth: 440, idealWidth: 520)
        .onAppear { draft = model.preference }
    }
}

// MARK: - Shared pieces

/// Determinate once the folder size is known, indeterminate before; always shows elapsed time so a
/// long model call never looks frozen.
private struct ArchiveRunProgressBar: View {
    let progress: ArchiveRunProgress?
    let detail: String?
    let startedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if let fraction = progress?.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView(value: nil as Double?)
                }
            }
            .progressViewStyle(.linear)
            .tint(Color.accentColor)
            .animation(.easeInOut(duration: 0.4), value: progress?.fraction)
            HStack(spacing: 8) {
                if let detail {
                    Text(detail).contentTransition(.numericText())
                }
                Spacer(minLength: 0)
                if let startedAt {
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        Text(elapsed(from: startedAt, to: context.date)).monospacedDigit()
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: 480)
        .accessibilityElement(children: .combine)
    }

    private func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return seconds < 3_600 ? String(format: "%d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3_600, seconds % 3_600 / 60, seconds % 60)
    }
}

private struct CardHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            Text(title).font(AppTokens.pageTitle).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct StepDots: View {
    let current: Int
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                Capsule()
                    .fill(index == current ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: index == current ? 18 : 7, height: 7)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(current + 1) 步，共 \(count) 步")
    }
}
