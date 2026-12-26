//
//  WorkbenchView.swift
//  inchspace
//
//  启动台只显示用户收藏的应用、目录与网站。
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkbenchView: WorkspacePage {
    @ObservedObject var repository: LaunchpadRepository
    @StateObject private var dragCoordinator = LaunchpadDragCoordinator()
    @State private var category: LaunchItemCategory = .application
    var openItem: @MainActor (LaunchItem) async throws -> LaunchpadOpenService.OpenedDestination = LaunchpadOpenService.open
    @State private var openingIDs = Set<UUID>()
    @State private var presentationID = 0
    @State private var openedGroupID: UUID?
    @State private var renameRequest: RenameRequest?
    @State private var websiteRequest: WebsiteEditRequest?
    @State private var reviewingUnavailable = false
    @State private var presentedError: PresentedError?
    @State private var unavailableItem: LaunchItem?
    @State private var unavailableMessage = ""
    @State private var applicationOpenPanel: NSOpenPanel?
    private var currentCapacity: Int { repository.library.layout.capacity }
    @EnvironmentObject private var visibilityController: AppVisibilityController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.launchpadRequest) private var launchpadRequest
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @State private var search = OverviewLibraryState()
    @State private var searchIndex = WorkspaceSearchIndex()
    @AppStorage(WorkspaceRecentResources.storageKey) private var viewed = WorkspaceRecentResources()
    @State private var focusSearch = 0
    @State private var endSearch = 0

    private var results: [WorkspaceEntry] {
        guard search.isVisible else { return [] }
        return searchIndex.matches(search.searchTerm, entries: repository.library.searchCatalog,
                                   kind: search.kind, from: .workspace, recent: viewed.targets)
    }

    private func subtitle(count: Int) -> String {
        let summary = "已收藏 \(count) 个\(category.title)"
        let preferences = visibilityController.preferences
        guard preferences.shortcutOpensLaunchpad, visibilityController.shortcutRegistrationError == nil else { return summary }
        return "\(summary) · \(preferences.shortcut.displayName) 随时唤起"
    }

    private var isShowingFavorites: Bool {
        isEnabled && !search.isVisible && !reviewingUnavailable && category == .application && openedGroupID == nil && !dragCoordinator.state.isEditing
    }

    private var canFocusSearch: Bool {
        isEnabled && !reviewingUnavailable && openedGroupID == nil && dragCoordinator.state.phase == .idle
            && renameRequest == nil && websiteRequest == nil && presentedError == nil && unavailableItem == nil
    }

    var pageContent: some View {
        let count = repository.library.items.lazy.filter { $0.category == category }.count
        let unavailableCount = repository.library.items.count { !$0.isAvailable }
        ZStack {
            savedShortcuts
                .frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
                .allowsHitTesting(openedGroupID == nil)
                .accessibilityHidden(openedGroupID != nil)
                .disabled(openedGroupID != nil || reviewingUnavailable)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: openedGroupID)

            if let openedGroupID,
               let group = repository.group(withID: openedGroupID) {
                LaunchpadGroupOverlay(
                    group: group,
                    repository: repository,
                    dragCoordinator: dragCoordinator,
                    pageCapacity: currentCapacity,
                    onOpenItem: open,
                    onRepair: repair,
                    onRenameItem: { item in
                        renameRequest = RenameRequest(kind: .item(item.id), name: item.name)
                    },
                    onDismiss: { self.openedGroupID = nil }
                )
                .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
                .zIndex(2)
            }
        }
        .appWindowToolbar(.workspace, subtitle: subtitle(count: count)) {
            if unavailableCount > 0 {
                Button("已知不可用 \(unavailableCount)", systemImage: "exclamationmark.triangle") {
                    guard !reviewingUnavailable, openedGroupID == nil, dragCoordinator.state.phase == .idle else { return }
                    presentationID += 1
                    reviewingUnavailable = true
                }
                .labelStyle(.titleAndIcon).monospacedDigit()
                .help("查看所有分类中已知不可用的收藏")
                .accessibilityIdentifier("launchpad.unavailable")
                .disabled(openedGroupID != nil || dragCoordinator.state.phase != .idle || reviewingUnavailable)
            }
            if count > 0 {
                Button(category.addTitle, systemImage: "plus", action: addCurrentCategory)
                    .appPrimaryToolbarAction().help("\(category.addTitle)（⌘N）")
                    .disabled(openedGroupID != nil || reviewingUnavailable || !dragCoordinator.state.allowsAdding)
                    .accessibilityIdentifier("launchpad.add")
            }
        }
        .appCommands {
            if canFocusSearch {
                AppCommand("搜索启动台收藏", key: "f") { if canFocusSearch { focusSearch += 1 } }
            }
            if openedGroupID == nil && !reviewingUnavailable && dragCoordinator.state.allowsAdding {
                AppCommand(category.addTitle, key: "n", action: addCurrentCategory)
            }
            if count > 0 && !search.isVisible && !reviewingUnavailable && !dragCoordinator.state.isDragging {
                AppCommand(dragCoordinator.state.isEditing ? "完成整理" : "整理启动台", key: "e", action: toggleEditing)
            }
        }
        .onChange(of: launchpadRequest) {
            guard repository.requestedReview == nil else { return }
            cancelSearch()
            if category == .application { resetCategoryInteraction() }
            else { category = .application }
        }
        .onChange(of: repository.requestedReview, initial: true) { _, request in
            guard let request else { return }
            repository.requestedReview = nil
            guard let item = repository.item(withID: request) else { return }
            resetCategoryInteraction()
            category = item.category
            search = OverviewLibraryState(query: item.name, selectedID: .shortcut(item.id, item.category))
            focusSearch += 1
        }
        .onChange(of: category) { resetCategoryInteraction() }
        .onChange(of: isEnabled) {
            if !isEnabled {
                presentationID += 1
                dragCoordinator.cancelPress()
            }
        }
        .onChange(of: appearsActive) { if !appearsActive { dragCoordinator.cancelPress() } }
        .onChange(of: isShowingFavorites, initial: true) { _, active in
            visibilityController.isLaunchpadActive = active
        }
        .onDisappear {
            presentationID += 1
            visibilityController.isLaunchpadActive = false
        }
        .onChange(of: repository.library.layout) { _, _ in
            dragCoordinator.reset()
            openedGroupID = nil
        }
        .onChange(of: repository.library) { _, _ in
            if let openedGroupID, repository.group(withID: openedGroupID) == nil {
                self.openedGroupID = nil
            }
        }
        .onChange(of: repository.persistenceError, initial: true) { _, message in
            if let message, !reviewingUnavailable {
                presentedError = PresentedError(title: "持久化错误", message: message)
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: renameRequest != nil || websiteRequest != nil || reviewingUnavailable)
        .sheet(isPresented: $reviewingUnavailable, onDismiss: {
            if let message = repository.persistenceError { presentedError = PresentedError(title: "收藏未保存", message: message) }
        }) { LaunchpadUnavailableSheet(repository: repository) }
        .sheet(item: $renameRequest) { request in
            RenameSheet(request: request) { name in
                switch request.kind {
                case let .item(id): repository.renameItem(id: id, to: name)
                case let .group(id): repository.renameGroup(id: id, to: name)
                }
            }
        }
        .sheet(item: $websiteRequest) { request in
            WebsiteEditorSheet(item: request.item, repository: repository)
        }
        .alert(item: $presentedError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好")))
        }
        .confirmationDialog("无法打开入口", isPresented: Binding(
            get: { unavailableItem != nil },
            set: { if !$0 { unavailableItem = nil } }
        ), titleVisibility: .visible) {
            if let item = unavailableItem {
                Button("重新选择\(item.category.title)…") { chooseReplacement(for: item) }
            }
            Button("取消", role: .cancel) { unavailableItem = nil }
        } message: {
            Text("\(unavailableMessage)\n重新选择会保留此入口的名称、分组和位置，不会自动打开目标。")
        }
        .onExitCommand {
            guard !reviewingUnavailable else { return }
            if search.isVisible {
                cancelSearch()
            } else if openedGroupID != nil {
                openedGroupID = nil
            } else if dragCoordinator.state.phase != .idle {
                repository.cancelInteractiveMutation()
                dragCoordinator.reset()
            }
        }
    }

    private var savedShortcuts: some View {
        VStack(alignment: .leading, spacing: 0) {
            if repository.removedDuplicateCount > 0 {
                AppBanner("已清理 \(repository.removedDuplicateCount) 个重复的收藏入口。", severity: .info, actionTitle: "知道了") {
                    repository.removedDuplicateCount = 0
                }
                .padding(.horizontal, AppTokens.compactMargin)
            }
            HStack(spacing: AppTokens.rowGap) {
                if search.isVisible {
                    WorkspaceTypeFilter(kind: $search.kind, choices: WorkspaceSearchKind.shortcuts)
                    Text("\(results.count) 项").font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("启动台分类", selection: $category) {
                        ForEach(LaunchItemCategory.allCases) { kind in
                            Text(kind.sectionTitle).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .accessibilityIdentifier("launchpad.section")
                }
                Spacer(minLength: 0)
                LocalToolSearchField(prompt: "搜索全部收藏和分组", text: $search.query, focusRequest: focusSearch,
                                     endEditingRequest: endSearch, onCancel: cancelSearch, onSubmit: {
                    if let entry = search.selection(in: results) { openResult(entry.id) }
                }, onMove: { step in
                    let entries = results
                    return search.move(step, in: entries)
                }, typeToSearch: !dragCoordinator.state.isEditing && openedGroupID == nil)
                    .disabled(dragCoordinator.state.isEditing || dragCoordinator.state.isDragging)
            }
            .padding(.horizontal, AppTokens.compactMargin).frame(height: 56)
            Divider()
            ZStack {
                // Leave the grid mounted to retain its page, keyboard selection and any batch feedback.
                LaunchpadGridView(
                    category: category, repository: repository, dragCoordinator: dragCoordinator, openedGroupID: $openedGroupID,
                    onOpenItem: open, onRepair: repair,
                    onRenameItem: { renameRequest = RenameRequest(kind: .item($0.id), name: $0.name) },
                    onRenameGroup: { renameRequest = RenameRequest(kind: .group($0.id), name: $0.name) },
                    onAddItem: addCurrentCategory,
                    onEditWebsite: { websiteRequest = WebsiteEditRequest(item: $0) }, onError: present
                )
                .environment(\.pauseWebsiteIcons, search.isVisible || reviewingUnavailable || !isEnabled)
                .disabled(search.isVisible).opacity(search.isVisible ? 0 : 1).accessibilityHidden(search.isVisible)
                if search.isVisible {
                    let entries = results
                    WorkspaceSearchResults(results: entries, selectedID: search.selection(in: entries)?.id,
                                           onSelect: openResult, clear: {
                        if search.kind != .all { search.kind = .all } else { cancelSearch() }
                    }, filtered: search.kind != .all, launchpad: repository, repair: repair)
                }
            }.padding(.horizontal, 12).padding(.bottom, 12)
        }
    }

    private func cancelSearch() {
        search = OverviewLibraryState()
        endSearch += 1
    }

    private func openResult(_ target: WorkspaceEntry.Target) {
        guard case .shortcut(let id, let category) = target,
              let item = repository.item(withID: id), item.category == category else { return }
        open(item)
    }

    private func repair(_ item: LaunchItem) {
        if item.category == .website { websiteRequest = WebsiteEditRequest(item: item) }
        else { chooseReplacement(for: item) }
    }

    private func resetCategoryInteraction() {
        presentationID += 1
        repository.cancelInteractiveMutation()
        dragCoordinator.reset()
        openedGroupID = nil
    }

    private func toggleEditing() {
        if dragCoordinator.state.isEditing { dragCoordinator.reset() } else { dragCoordinator.enterEditing() }
    }

    private func addCurrentCategory() {
        guard canAddItem else { return }
        switch category {
        case .application: chooseApplications()
        case .directory: chooseDirectory()
        case .website: websiteRequest = WebsiteEditRequest(item: nil)
        }
    }

    private func chooseApplications() {
        // Reuse the panel so AppKit keeps the browser's icon presentation between
        // consecutive additions instead of rebuilding it with a different view mode.
        let panel = applicationOpenPanel ?? NSOpenPanel()
        applicationOpenPanel = panel
        panel.title = "添加应用到收藏"
        panel.prompt = "添加"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            let items = panel.urls.map { url in
                let bundle = Bundle(url: url)
                let bundleIdentifier = bundle?.bundleIdentifier ?? ""
                let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                return LaunchItem(
                    name: displayName,
                    category: .application,
                    target: .application(bundleIdentifier: bundleIdentifier, path: url.path),
                    bookmarkData: try? SecurityScopedBookmarkService.makeBookmark(for: url)
                )
            }
            addSelection(items)
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "添加目录"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.begin { response in
            guard response == .OK else { return }
            var failed = [String]()
            let items = panel.urls.compactMap { url -> LaunchItem? in
                do {
                    return LaunchItem(
                        name: url.lastPathComponent,
                        category: .directory,
                        target: .directory(path: url.path),
                        bookmarkData: try SecurityScopedBookmarkService.makeBookmark(for: url)
                    )
                } catch {
                    failed.append(url.lastPathComponent)
                    return nil
                }
            }
            addSelection(items, inaccessible: failed)
        }
    }

    private func addSelection(_ items: [LaunchItem], inaccessible: [String] = []) {
        guard canAddItem else { return }
        do {
            let duplicates = try repository.addBatch(items, capacity: currentCapacity)
            guard !duplicates.isEmpty || !inaccessible.isEmpty else { return }
            var messages = [String]()
            if !duplicates.isEmpty {
                messages.append(AppBatchConfirmation.message(names: duplicates.map(\.name), consequence: "已收藏，已跳过重复入口。"))
            }
            if !inaccessible.isEmpty {
                messages.append(AppBatchConfirmation.message(names: inaccessible, consequence: "无法保存目录授权，请检查访问权限后重试。"))
            }
            presentedError = PresentedError(title: "已添加 \(items.count - duplicates.count) 项，跳过 \(duplicates.count + inaccessible.count) 项",
                                            message: messages.joined(separator: "\n\n"))
        } catch {
            present(error)
        }
    }

    private func open(_ item: LaunchItem) {
        guard isEnabled, !reviewingUnavailable, repository.stillTargets(item), openingIDs.insert(item.id).inserted else { return }
        let source = presentationID
        Task {
            defer { openingIDs.remove(item.id) }
            guard repository.stillTargets(item) else { return }
            do {
                let destination = try await openItem(item)
                guard repository.stillTargets(item) else { return }
                repository.markOpened(itemID: item.id)
                viewed.record(.shortcut(item.id, item.category))
                // A slow launch must not minimize a newer invocation or a different tool.
                guard source == presentationID else { return }
                visibilityController.minimizeAfterSuccessfulOpen(destination)
            } catch {
                guard repository.stillTargets(item) else { return }
                repository.markUnavailable(itemID: item.id)
                guard source == presentationID else { return }
                if item.category == .website {
                    present(error)
                } else {
                    unavailableMessage = error.localizedDescription
                    unavailableItem = item
                }
            }
        }
    }

    private func chooseReplacement(for item: LaunchItem) {
        unavailableItem = nil
        LaunchpadRelocation.choose(item, in: repository) { presentedError = $0 }
    }

    private func present(_ error: Error) {
        presentedError = PresentedError(title: "无法完成操作", message: error.localizedDescription)
    }

    private var canAddItem: Bool {
        dragCoordinator.state.allowsAdding && openedGroupID == nil && !reviewingUnavailable
    }
}

extension LaunchItemCategory {
    var librarySymbol: String {
        switch self {
        case .application: "square.grid.2x2"
        case .directory: "folder"
        case .website: "safari"
        }
    }
}

struct PresentedError: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct RenameRequest: Identifiable {
    enum Kind { case item(UUID), group(UUID) }
    let id = UUID()
    let kind: Kind
    let name: String
}

struct RenameSheet: View {
    let request: RenameRequest
    let onSave: (String) -> Void
    @State private var name: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(request: RenameRequest, onSave: @escaping (String) -> Void) {
        self.request = request
        self.onSave = onSave
        _name = State(initialValue: request.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            AppFeatureTitle("重命名", tool: .workspace)
            TextField("名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($focused)
                .onSubmit(save)
            if LaunchpadRepository.normalizedName(name) == nil {
                Text("名称不能为空，请输入名称。").font(.callout).foregroundStyle(AppSeverity.error.color)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(LaunchpadRepository.normalizedName(name) == nil)
            }
        }
        .padding(24)
        .frame(width: 360)

    }

    private func save() {
        guard let trimmed = LaunchpadRepository.normalizedName(name) else { focused = true; return }
        onSave(trimmed)
        dismiss()
    }
}

struct WebsiteEditRequest: Identifiable {
    let id = UUID()
    let item: LaunchItem?
}

struct WebsiteEditorSheet: View {
    let item: LaunchItem?
    let repository: LaunchpadRepository
    @State private var name: String
    @State private var address: String
    @State private var iconAddress: String
    @State private var validationMessage: String?
    @State private var saveTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    init(item: LaunchItem?, repository: LaunchpadRepository) {
        self.item = item
        self.repository = repository
        _name = State(initialValue: item?.name ?? "")
        if case let .website(url) = item?.target {
            _address = State(initialValue: url)
        } else {
            _address = State(initialValue: "")
        }
        _iconAddress = State(initialValue: item?.iconReference ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AppFeatureTitle(item == nil ? "添加网站" : "编辑网站", tool: .workspace)
            VStack(alignment: .leading, spacing: 12) {
                websiteField("网址", text: $address, prompt: "example.com")
                websiteField("名称（可选）", text: $name, prompt: "留空则读取网页标题")
                websiteField("图标网址（可选）", text: $iconAddress, prompt: "留空则使用网站图标")
            }
            .padding(16)
            .appSurface(cornerRadius: AppTokens.radiusPanel)

            Text("名称或图标网址留空时，保存会读取网页信息。")
                .font(.callout).foregroundStyle(.secondary)

            if let validationMessage {
                Text(validationMessage)
                    .font(.callout)
                    .foregroundStyle(AppSeverity.error.color)
            }

            HStack {
                if saveTask != nil {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在读取网页信息…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { cancelSave(); dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saveTask != nil)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onDisappear(perform: cancelSave)
    }

    private func websiteField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.callout.weight(.medium))
                .accessibilityHidden(true)
            TextField(title, text: Binding(get: { text.wrappedValue }, set: { value in
                guard value != text.wrappedValue else { return }
                cancelSave()
                validationMessage = nil
                text.wrappedValue = value
            }), prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
        }
    }

    private func cancelSave() {
        saveTask?.cancel()
        saveTask = nil
    }

    private func save() {
        guard saveTask == nil else { return }
        validationMessage = nil
        saveTask = Task { [name, address, iconAddress] in
            defer { if !Task.isCancelled { saveTask = nil } }
            do {
                try await repository.saveWebsite(replacing: item, name: name, address: address, iconAddress: iconAddress)
                if let item { LaunchpadIconProvider.shared.invalidate(item) }
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                validationMessage = error.localizedDescription
            }
        }
    }
}
