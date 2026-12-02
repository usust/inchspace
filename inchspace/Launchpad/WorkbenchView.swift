//
//  WorkbenchView.swift
//  inchspace
//
//  工作台页面：分类、添加入口、网格与分组浮层的组合层。
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkbenchView: View {
    @ObservedObject var repository: LaunchpadRepository
    @StateObject private var dragCoordinator = LaunchpadDragCoordinator()
    @State private var category: LaunchItemCategory = .application
    @State private var openedGroupID: UUID?
    @State private var renameRequest: RenameRequest?
    @State private var websiteRequest: WebsiteEditRequest?
    @State private var presentedError: PresentedError?
    @State private var unavailableItem: LaunchItem?
    @State private var unavailableMessage = ""
    @State private var applicationOpenPanel: NSOpenPanel?
    private var currentCapacity: Int { repository.library.layout.capacity }
    @EnvironmentObject private var visibilityController: AppVisibilityController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    AppFeatureTitle("启动台", subtitle: "已收藏 \(repository.library.items.count) 个快捷入口")
                    Spacer(minLength: 8)
                    if repository.library.items.contains(where: { $0.category == category }) {
                        Button(category.addTitle, systemImage: "plus", action: addCurrentCategory)
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                            .keyboardShortcut("n", modifiers: .command)
                    }
                }

                LaunchpadHeaderView(category: $category, items: repository.library.items)

                LaunchpadGridView(
                    category: category,
                    repository: repository,
                    dragCoordinator: dragCoordinator,
                    openedGroupID: $openedGroupID,
                    onOpenItem: open,
                    onRenameItem: { item in
                        renameRequest = RenameRequest(kind: .item(item.id), name: item.name)
                    },
                    onRenameGroup: { group in
                        renameRequest = RenameRequest(kind: .group(group.id), name: group.name)
                    },
                    onAddItem: addCurrentCategory,
                    onEditWebsite: { websiteRequest = WebsiteEditRequest(item: $0) },
                    onError: present
                )
                .appSurface(cornerRadius: 22)
            }
            .padding(AppLayout.pagePadding)
            .allowsHitTesting(openedGroupID == nil)
            .accessibilityHidden(openedGroupID != nil)
            .blur(radius: openedGroupID == nil ? 0 : 2)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: openedGroupID)

            if let openedGroupID,
               let group = repository.group(withID: openedGroupID) {
                LaunchpadGroupOverlay(
                    group: group,
                    repository: repository,
                    dragCoordinator: dragCoordinator,
                    pageCapacity: currentCapacity,
                    onOpenItem: open,
                    onRenameItem: { item in
                        renameRequest = RenameRequest(kind: .item(item.id), name: item.name)
                    },
                    onDismiss: { self.openedGroupID = nil }
                )
                .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
                .zIndex(2)
            }
        }
        .onChange(of: category) { _, _ in
            repository.cancelInteractiveMutation()
            dragCoordinator.reset()
            openedGroupID = nil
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
        .onChange(of: repository.persistenceError) { _, message in
            if let message {
                presentedError = PresentedError(title: "持久化错误", message: message)
            }
        }
        .sheet(item: $renameRequest) { request in
            RenameSheet(request: request) { name in
                switch request.kind {
                case let .item(id): repository.renameItem(id: id, to: name)
                case let .group(id): repository.renameGroup(id: id, to: name)
                }
            }
        }
        .sheet(item: $websiteRequest) { request in
            WebsiteEditorSheet(item: request.item) { name, url, iconReference in
                saveWebsite(request.item, name: name, url: url, iconReference: iconReference)
            }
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
            if openedGroupID != nil {
                openedGroupID = nil
            } else if dragCoordinator.state.phase != .idle {
                repository.cancelInteractiveMutation()
                dragCoordinator.reset()
            }
        }
    }

    private func addCurrentCategory() {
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
        panel.title = "添加程序"
        panel.prompt = "添加"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls {
                let bundle = Bundle(url: url)
                let bundleIdentifier = bundle?.bundleIdentifier ?? ""
                let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                let bookmark = try? SecurityScopedBookmarkService.makeBookmark(for: url)
                let item = LaunchItem(
                    name: displayName,
                    category: .application,
                    target: .application(bundleIdentifier: bundleIdentifier, path: url.path),
                    bookmarkData: bookmark
                )
                do {
                    try repository.add(item, capacity: currentCapacity)
                } catch {
                    present(error)
                }
            }
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "添加目录"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let bookmark = try SecurityScopedBookmarkService.makeBookmark(for: url)
                let item = LaunchItem(
                    name: url.lastPathComponent,
                    category: .directory,
                    target: .directory(path: url.path),
                    bookmarkData: bookmark
                )
                try repository.add(item, capacity: currentCapacity)
            } catch {
                present(error)
            }
        }
    }

    private func saveWebsite(_ existing: LaunchItem?, name: String, url: URL, iconReference: String?) {
        do {
            if let existing {
                LaunchpadIconProvider.shared.invalidate(existing)
                try repository.updateItem(
                    id: existing.id,
                    name: name,
                    target: .website(url: url.absoluteString),
                    iconReference: .some(iconReference)
                )
            } else {
                try repository.add(
                    LaunchItem(
                        name: name,
                        category: .website,
                        target: .website(url: url.absoluteString),
                        iconReference: iconReference
                    ),
                    capacity: currentCapacity
                )
            }
        } catch {
            present(error)
        }
    }

    private func open(_ item: LaunchItem) {
        Task {
            do {
                let destination = try await LaunchpadOpenService.open(item)
                repository.markOpened(itemID: item.id)
                visibilityController.minimizeAfterSuccessfulOpen(destination)
            } catch {
                repository.markUnavailable(itemID: item.id)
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
        let panel = NSOpenPanel()
        panel.title = "重新选择\(item.category.title)"
        panel.prompt = "使用此目标"
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = item.category == .application
        panel.canChooseDirectories = item.category == .directory
        if item.category == .application { panel.allowedContentTypes = [.application] }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let bookmark = try SecurityScopedBookmarkService.makeBookmark(for: url)
                let target: LaunchTarget
                if item.category == .application {
                    target = .application(bundleIdentifier: Bundle(url: url)?.bundleIdentifier ?? "", path: url.path)
                } else {
                    target = .directory(path: url.path)
                }
                try repository.updateItem(id: item.id, target: target, bookmarkData: bookmark)
                LaunchpadIconProvider.shared.invalidate(item)
            } catch {
                present(error)
            }
        }
    }

    private func present(_ error: Error) {
        presentedError = PresentedError(title: "无法完成操作", message: error.localizedDescription)
    }
}

struct LaunchpadHeaderView: View {
    @Binding var category: LaunchItemCategory
    let items: [LaunchItem]
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            ForEach(LaunchItemCategory.allCases) { item in
                let selected = category == item
                let count = items.lazy.filter { $0.category == item }.count
                Button {
                    category = item
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.librarySymbol)
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 20)
                            .accessibilityHidden(true)
                        Text(item.title)
                            .font(.system(size: 14, weight: selected ? .semibold : .regular))
                        Spacer(minLength: 0)
                        Text(count, format: .number)
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .foregroundStyle(selected ? Color.accentColor : .primary)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                        if selected {
                            if reduceTransparency || contrast == .increased {
                                shape.fill(Color(nsColor: .controlBackgroundColor))
                            } else {
                                shape.fill(.clear).glassEffect(.regular.tint(Color.accentColor.opacity(0.12)), in: shape)
                            }
                            shape.strokeBorder(Color.accentColor.opacity(contrast == .increased ? 1 : 0.45))
                        } else {
                            shape.fill(Color.secondary.opacity(0.055))
                        }
                    }
                    .contentShape(.rect(cornerRadius: 14))
                }
                .buttonStyle(AppCardButtonStyle())
                .accessibilityLabel(item.title)
                .accessibilityValue("\(count) 个快捷入口")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("分类")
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
    @Environment(\.dismiss) private var dismiss

    init(request: RenameRequest, onSave: @escaping (String) -> Void) {
        self.request = request
        self.onSave = onSave
        _name = State(initialValue: request.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                AppIconTile(symbol: "pencil", size: 38)
                AppFeatureTitle("重命名")
            }
            TextField("名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 360)
        .background(AppPageBackground())
    }

    private func save() {
        onSave(name)
        dismiss()
    }
}

struct WebsiteEditRequest: Identifiable {
    let id = UUID()
    let item: LaunchItem?
}

struct WebsiteEditorSheet: View {
    let item: LaunchItem?
    let onSave: (String, URL, String?) -> Void
    @State private var name: String
    @State private var address: String
    @State private var iconAddress: String
    @State private var validationMessage: String?
    @State private var isResolving = false
    @Environment(\.dismiss) private var dismiss

    init(item: LaunchItem?, onSave: @escaping (String, URL, String?) -> Void) {
        self.item = item
        self.onSave = onSave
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
            HStack(spacing: 12) {
                AppIconTile(symbol: "safari", size: 40)
                AppFeatureTitle(item == nil ? "添加网站" : "编辑网站")
            }
            VStack(alignment: .leading, spacing: 12) {
                websiteField("网址", text: $address, prompt: "example.com")
                websiteField("名称（可选）", text: $name, prompt: "留空则读取网页标题")
                websiteField("图标网址（可选）", text: $iconAddress, prompt: "留空则使用网站图标")
            }
            .padding(16)
            .appSurface(cornerRadius: 16)

            if let validationMessage {
                Text(validationMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                if isResolving {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在读取网页信息…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isResolving)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(AppPageBackground())
    }

    private func websiteField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.callout.weight(.medium))
                .accessibilityHidden(true)
            TextField(title, text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
        }
    }

    private func save() {
        guard let url = LaunchpadOpenService.normalizedWebsiteURL(from: address) else {
            validationMessage = "请输入有效的 HTTP 或 HTTPS 地址。"
            return
        }
        let trimmedIcon = iconAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedIcon = trimmedIcon.isEmpty ? nil : LaunchpadOpenService.normalizedWebsiteURL(from: trimmedIcon)
        if !trimmedIcon.isEmpty, normalizedIcon == nil {
            validationMessage = "图标网址无效。"
            return
        }

        isResolving = true
        validationMessage = nil
        Task {
            let metadata = await WebsiteMetadataService.metadata(for: url)
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = trimmedName.isEmpty
                ? (metadata?.title ?? url.host(percentEncoded: false) ?? url.absoluteString)
                : trimmedName
            let resolvedIcon = normalizedIcon?.absoluteString
                ?? metadata?.iconURLs.first?.absoluteString
            onSave(resolvedName, url, resolvedIcon)
            dismiss()
        }
    }
}
