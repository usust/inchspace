import AppKit
import SwiftUI

struct AppLanguageView: WorkspacePage {
    @StateObject private var model = AppLanguageViewModel()
    @ObservedObject private var petRoute = PetFileRoute.shared
    @SceneStorage("language.query") private var query = ""
    @SceneStorage("language.source") private var source = AppLanguageFilter.all.rawValue
    @SceneSelection<String>("language.selection") private var savedSelection

    var pageContent: some View {
        AppLanguageWorkbenchView(model: model)
            .preference(key: UnsavedInlineEdits.self, value: !model.drafts.isEmpty)
            .task {
                guard model.applications.isEmpty else { consumePetRequest(); return }
                let restored = savedSelection
                model.search = query
                model.filter = AppLanguageFilter(rawValue: source) ?? .all
                await model.refresh()
                guard !Task.isCancelled else { return }
                model.selections = restored.intersection(model.filteredApplications.map(\.id))
                consumePetRequest()
            }
            .onChange(of: petRoute.id(for: .appLanguage)) { _, _ in consumePetRequest() }
            .onChange(of: model.isScanning) { _, scanning in if !scanning { consumePetRequest() } }
            .onChange(of: model.search) { _, value in query = value }
            .onChange(of: model.filter) { _, value in source = value.rawValue }
            .onChange(of: model.selections) { _, value in savedSelection = value; model.loadPreference() }
    }

    private func consumePetRequest() {
        guard !model.isScanning, let url = petRoute.take(.appLanguage) else { return }
        model.selectDroppedApp(url)
    }
}

struct AppLanguageWorkbenchView: View {
    @ObservedObject var model: AppLanguageViewModel
    @SceneStorage("language.inspector") private var showsInspector = true
    @State private var compact = false
    @State private var compactInspectorRequested = false
    @State private var searchRequest = 0

    @ObservedObject private var batch: AppBatchOperation<String>
    @State private var languageTargets: [LanguageApplication] = []
    @State private var draftLanguage = ""
    @FocusState private var listFocused: Bool

    init(model: AppLanguageViewModel) {
        self.model = model
        self.batch = model.batch
    }

    private var selectedApps: [LanguageApplication] { model.filteredApplications.filter { model.selections.contains($0.id) } }
    private var languages: [String] { Set(languageTargets.flatMap(\.languages)).sorted() }
    private var hasSheet: Bool { model.languageLookup != nil || !languageTargets.isEmpty }
    private var canOpenLookup: Bool {
        guard !hasSheet, !model.isBusy, !model.isScanning else { return false }
        return model.selections.isEmpty ? !model.filteredApplications.isEmpty : selectedApps.count == model.selections.count
    }

    var body: some View {
        browser
            .appInspector(isPresented: $showsInspector, storageKey: "language.inspectorWidth", selectionKey: model.selections, width: 360,
                          presentsInCompactWidth: compactInspectorRequested && model.selection != nil) {
                applicationDetail
            }
            .onGeometryChange(for: Bool.self) { $0.size.width < AppTokens.inspectorBreakpoint } action: { compact = $0 }
            .onChange(of: model.isScanning) { previous, scanning in
                if previous && !scanning { AccessibilityNotification.Announcement("扫描完成，共 \(model.applications.count) 个应用").post() }
            }
            .onChange(of: model.selection) { _, selection in
                if selection == nil { compactInspectorRequested = false }
                else if !compact { showsInspector = true }
            }
            .onChange(of: showsInspector) { _, showing in if !showing { compactInspectorRequested = false } }
            .disabled(hasSheet)
            .preference(key: WorkspaceEditorPresented.self, value: hasSheet)
            .sheet(item: $model.languageLookup) { lookup in
                AppLanguageLookupView(lookup: lookup, isCurrent: lookup.isCurrent(in: model), selectDeclaring: { code in
                    guard languageTargets.isEmpty, model.selectDeclaringApps(code, in: lookup.id) else { return false }
                    listFocused = true
                    return true
                }, close: { model.closeLanguageLookup(lookup.id) })
            }
            .sheet(isPresented: Binding(get: { !languageTargets.isEmpty }, set: { if !$0 { languageTargets = [] } })) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("为 \(languageTargets.count) 个应用设置语言").font(.title3.bold())
                    Picker("显示语言", selection: $draftLanguage) {
                        ForEach(languages, id: \.self) { Text("\(LanguageApplication.languageName($0)) · \($0)").tag($0) }
                    }
                    Text("未声明该语言的应用会跳过。更改在下次启动应用时生效。").font(.callout).foregroundStyle(.secondary)
                    HStack { Spacer(); Button("取消") { languageTargets = [] }.keyboardShortcut(.cancelAction)
                        Button("设置语言") { model.apply(draftLanguage, to: languageTargets) { listFocused = true }; languageTargets = [] }.keyboardShortcut(.defaultAction).disabled(draftLanguage.isEmpty)
                    }
                }.padding(24).frame(width: 430)
            }
            .appCommands {
                if !hasSheet {
                    AppCommand("搜索应用", key: "f") { searchRequest += 1 }
                    AppCommand("显示或隐藏检查器", key: "i", modifiers: [.command, .option]) {
                        let visible = showsInspector && (!compact || compactInspectorRequested)
                        compactInspectorRequested = !visible
                        showsInspector = !visible
                    }
                }
                if canOpenLookup { AppCommand("按语言查找应用…", action: openLookup) }
                if !hasSheet, !selectedApps.isEmpty, !model.isBusy, !model.isScanning {
                    AppCommand("为 \(selectedApps.count) 个应用设置语言…") { chooseLanguage(selectedApps) }
                    AppCommand("恢复 \(selectedApps.count) 个应用跟随系统") { model.apply(nil, to: selectedApps) { listFocused = true } }
                }
                if !hasSheet, !model.isBusy, !model.isScanning {
                    AppCommand("重新扫描应用", key: "r", action: refresh)
                    AppCommand("添加应用…", key: "n", action: model.addApplication)
                }
            }
        .appWindowToolbar(.appLanguage, subtitle: "\(model.applications.count) 个应用") {
            if model.isScanning { ProgressView("正在扫描应用").controlSize(.small) }
            Button("按语言查找应用…", systemImage: "character.magnify", action: openLookup)
                .disabled(!canOpenLookup).help(busyHelp ?? "按语言查找已选应用，未选择时查询当前筛选结果")
            Button("重新扫描", systemImage: "arrow.clockwise", action: refresh)
                .disabled(hasSheet || model.isBusy || model.isScanning).help(busyHelp ?? "重新扫描目录与 Spotlight 索引")
                .accessibilityLabel("重新扫描应用")
            Button("添加应用", systemImage: "plus", action: model.addApplication)
                .appPrimaryToolbarAction()
                .disabled(hasSheet || model.isBusy || model.isScanning).help(busyHelp ?? "选择本机应用")
                .accessibilityLabel("添加本机应用")
        }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            if let error = model.error { AppBanner(error, severity: .error, retry: refresh).padding(12) }
            if !model.warnings.isEmpty { AppBanner(model.warnings.joined(separator: "\n"), severity: .warning).padding(12) }
            applicationList
        }
    }

    private var busyHelp: String? {
        if model.isScanning { return "正在扫描应用目录" }
        if model.isBusy { return "正在保存或重启应用" }
        return nil
    }

    private func refresh() { model.error = nil; Task { await model.refresh() } }

    private var applicationList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                LocalToolSearchField(prompt: "搜索名称、标识或路径", text: $model.search, focusRequest: searchRequest)
                Picker("来源", selection: $model.filter) {
                    ForEach(AppLanguageFilter.allCases) { filter in Text(filter.accessibilityTitle).tag(filter) }
                }.pickerStyle(.menu)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12).disabled(model.isBusy)
                .help(model.isBusy ? "正在保存或重启所选应用" : "筛选应用列表")
            Divider()
            List(model.filteredApplications, selection: $model.selections) { app in
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                        .resizable().frame(width: 32, height: 32).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name).lineLimit(1)
                        Text(app.languages.isEmpty ? "未声明语言" : "\(app.languages.count) 种语言")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer(minLength: 0)
                    if model.drafts[app.id] != nil {
                        Image(systemName: "pencil").accessibilityLabel("有草稿").help("有未保存的语言设置")
                    }
                }.frame(minHeight: AppTokens.minRowHeight).tag(app.id).help(app.url.path)
            }
            .listStyle(.inset).disabled(model.isBusy)
            .accessibilityLabel("应用列表")
            .focused($listFocused)
            .appSelection($model.selections, visible: model.filteredApplications.map(\.id), ready: !model.isScanning, enabled: !hasSheet)
            .contextMenu(forSelectionType: String.self) { ids in
                let apps = model.filteredApplications.filter { ids.contains($0.id) }
                if ids.isEmpty { Button("全选可见应用") { model.selections = Set(model.filteredApplications.map(\.id)) }; Button("重新扫描", action: refresh) }
                else {
                    if let id = ids.first, ids.count == 1 { Button("查看语言设置") { model.selection = id; presentInspector() } }
                    batchActions(apps)
                    AppCopyButton("复制应用路径", text: { apps.map(\.url.path).joined(separator: "\n") })
                }
            } primaryAction: { ids in if ids.count == 1 { model.selections = ids; presentInspector() } }
            .overlay {
                if model.filteredApplications.isEmpty {
                    if model.isScanning { ProgressView("正在读取本机应用…") }
                    else if !model.search.isEmpty || model.filter != .all {
                        AppEmptyState("没有匹配的应用", symbol: "magnifyingglass", description: "更改关键词或应用来源。", actionTitle: "清除筛选") { model.search = ""; model.filter = .all }
                    } else {
                        AppEmptyState("暂无应用", symbol: "app", description: "请选择本机应用以配置显示语言。", actionTitle: "添加应用", action: model.addApplication)
                    }
                }
            }
            Divider()
            AppBatchFeedback(operation: batch, resultText: { result in
                result.replacingOccurrences(of: "设置应用语言 · 成功 ", with: "已设置 ")
                    .replacingOccurrences(of: "恢复跟随系统 · 成功 ", with: "已恢复跟随系统 ")
            })
            if model.selections.isEmpty {
                Text("显示 \(model.filteredApplications.count) / 共 \(model.applications.count)").font(.caption)
                    .foregroundStyle(.secondary).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading).padding(12)
            } else {
                AppBatchBar(count: model.selections.count, clear: { model.selections.removeAll() }) {
                    if compact, model.selection != nil { Button("查看设置", action: presentInspector) }
                    batchActions(selectedApps)
                }
            }
        }
    }

    private func presentInspector() { compactInspectorRequested = true; showsInspector = true }

    private func openLookup() {
        guard canOpenLookup else { return }
        model.openLanguageLookup()
    }

    private func chooseLanguage(_ apps: [LanguageApplication]) {
        guard !hasSheet, !model.isBusy, !model.isScanning else { return }
        draftLanguage = Set(apps.flatMap(\.languages)).sorted().first ?? ""
        languageTargets = apps
    }

    @ViewBuilder private func batchActions(_ apps: [LanguageApplication]) -> some View {
        Button("设置同一语言…") { chooseLanguage(apps) }.disabled(model.isBusy || model.isScanning || apps.allSatisfy { $0.languages.isEmpty })
        Button("立即恢复 \(apps.count) 个应用跟随系统") { model.apply(nil, to: apps) { listFocused = true } }.disabled(model.isBusy || model.isScanning)
    }

    private var applicationDetail: some View {
        AppInspector("应用语言设置") {
            if let app = model.selectedApp {
                VStack(alignment: .leading, spacing: 8) {
                    Text(app.name).font(.headline).textSelection(.enabled)
                    Text(app.bundleIdentifier ?? "无应用标识").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Text(app.url.path).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("在访达中显示", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([app.url]) }
                }
                Divider()
                let hasChanges = model.selectedLanguage != model.savedLanguage
                let unavailableReason = AppLanguageRestartService.unavailableReason(for: app)
                let editingHelp = busyHelp ?? (model.preferenceReadable ? nil : "无法读取应用的语言偏好设置")
                Text("当前设置 · \(model.savedLanguage.isEmpty ? "跟随系统" : LanguageApplication.languageName(model.savedLanguage))")
                    .font(.callout).foregroundStyle(.secondary)
                Picker("显示语言", selection: Binding(get: { model.selectedLanguage }, set: model.chooseDraft)) {
                    Text("跟随系统").tag("")
                    if !model.savedLanguage.isEmpty && !app.languages.contains(model.savedLanguage) {
                        Text("\(LanguageApplication.languageName(model.savedLanguage))（现有设置）").tag(model.savedLanguage)
                    }
                    ForEach(app.languages, id: \.self) { Text("\(LanguageApplication.languageName($0)) · \($0)").tag($0) }
                }.disabled(!model.preferenceReadable || model.isBusy || model.isScanning)
                    .help(editingHelp ?? "选择该应用的显示语言")
                if hasChanges {
                    Button("放弃草稿") { model.chooseDraft(model.savedLanguage) }.buttonStyle(.link)
                        .disabled(!model.preferenceReadable || model.isBusy || model.isScanning)
                }
                HStack {
                    Button("保存") { Task { await model.save() } }.buttonStyle(.bordered)
                        .disabled(!hasChanges || !model.preferenceReadable || model.isBusy || model.isScanning)
                        .help(editingHelp ?? (hasChanges ? "保存语言设置" : "选择其他语言后可保存"))
                    Button(hasChanges ? "保存并重启" : "重启应用") {
                        Task { if hasChanges { await model.save(restart: true) } else { await model.restartSelectedApplication() } }
                    }.buttonStyle(.borderedProminent)
                        .disabled(unavailableReason != nil || !model.preferenceReadable || model.isBusy || model.isScanning)
                        .help(editingHelp ?? unavailableReason ?? "退出并重新打开所选应用")
                }
                if let unavailableReason { Text(unavailableReason).font(.caption).foregroundStyle(.secondary) }
                if app.languages.count < 2 { Text("此应用未提供多语言支持。").font(.caption).foregroundStyle(.secondary) }
                if app.bundleIdentifier == nil { Text("缺少应用标识，无法保存语言设置。").font(.caption).foregroundStyle(.secondary) }
                if model.isBusy { ProgressView(model.isRestarting ? "正在重启…" : "正在保存…").controlSize(.small) }
                if let status = model.status, !model.isBusy { AppBanner(status, severity: .info) }
                if compact, let error = model.error { AppBanner(error, severity: .error) }
            } else if model.selections.count > 1 { Text("已选 \(model.selections.count) 个应用"); batchActions(selectedApps) } else {
                AppEmptyState("请选择应用", symbol: "character.bubble", description: "在列表中选择应用，查看可用语言和当前设置。")
            }
        }
    }
}
