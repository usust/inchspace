import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let inchspaceBackup = UTType(exportedAs: "vip.lylab.inchspace.configuration-backup", conformingTo: .json)
}

struct ConfigurationBackupSettingsSection: View {
    @ObservedObject var repository: LaunchpadRepository
    @ObservedObject var preferences: AppWindowPreferences
    @State private var isChoosingFile = false
    @State private var comparing = false
    @State private var isBusy = false
    @State private var preview: ImportPreview?
    @State private var pendingImport: (ConfigurationBackup, Set<ConfigurationBackup.Section>)?
    @State private var choosesExportSections = false
    @State private var exportSelection = ConfigurationBackup.allSections
    @State private var importSelection = Set<ConfigurationBackup.Section>()
    @State private var pendingExport = false
    @State private var message: String?
    @State private var messageSeverity: AppSeverity = .info
    @State private var messageTitle = "配置备份"
    private let coordinator = ConfigurationImportCoordinator()

    private var occupied: Bool {
        isBusy || comparing || isChoosingFile || preview != nil || choosesExportSections || pendingExport || pendingImport != nil
    }

    var body: some View {
        Group {
            Section("配置备份") {
                LabeledContent("选择要备份的内容") {
                    Button("导出配置…") { choosesExportSections = true }.disabled(occupied)
                }
                LabeledContent("从备份恢复") {
                    Button("导入配置…") { isChoosingFile = true }.disabled(occupied)
                }
                LabeledContent("只读查看配置差异") {
                    Button("对比两份备份…") { comparing = true }.disabled(occupied)
                }
                Text("可单独迁移启动台、通用设置、导航与总览布局、工具偏好。导入前会保存所选分区的本机恢复备份。")
                    .font(.callout).foregroundStyle(.secondary)
                if isBusy { ProgressView("正在处理配置…").controlSize(.small) }
            }
            Section("恢复记录") {
                LabeledContent("导入前的本机备份") { Button("在访达中查看", action: revealRecoveryDirectory).disabled(occupied) }
            }
            if let message {
                Section { AppBanner(messageTitle + "\n" + message, severity: messageSeverity) }
            }
        }
        .sheet(isPresented: $comparing) { ConfigurationBackupComparisonView() }
        .fileImporter(
            isPresented: $isChoosingFile,
            allowedContentTypes: [.inchspaceBackup],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                if let url = urls.first { readImport(url) }
            case let .failure(error):
                let cocoaError = error as NSError
                if cocoaError.domain == NSCocoaErrorDomain && cocoaError.code == NSUserCancelledError { return }
                showMessage("无法读取配置", error.localizedDescription)
            }
        }
        .sheet(isPresented: $choosesExportSections, onDismiss: {
            if pendingExport { pendingExport = false; exportConfiguration() }
        }) {
            AppEditorSheet("选择导出内容", width: 500) {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    BackupSectionChoices(available: ConfigurationBackup.allSections, selection: $exportSelection)
                    Text("备份为明文 JSON，可能包含网站地址和本机路径。请妥善保存。不会导出密码库、设备授权、终端会话、环境变量、命令或快捷键。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(AppTokens.cardPadding)
            } footer: {
                Button("取消", role: .cancel) { choosesExportSections = false }.keyboardShortcut(.cancelAction)
                Button("选择保存位置…") { pendingExport = true; choosesExportSections = false }
                    .keyboardShortcut(.defaultAction).disabled(exportSelection.isEmpty)
            }
        }
        .sheet(item: $preview, onDismiss: {
            guard let (document, selection) = pendingImport else { return }
            pendingImport = nil
            applyImport(document, selection: selection)
        }) { candidate in
            ConfigurationImportPreview(document: candidate.document, fileName: candidate.fileName, localLibrary: repository.library, selection: $importSelection) {
                preview = nil
            } confirm: {
                pendingImport = (candidate.document, importSelection)
                preview = nil
            }
        }
    }

    private func readImport(_ url: URL) {
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try ConfigurationBackup.readData(from: url)
                }.value
                let document = try ConfigurationBackup.decode(data)
                importSelection = document.sections
                preview = ImportPreview(document: document, fileName: url.lastPathComponent)
            } catch {
                showMessage("无法读取配置", error.localizedDescription)
            }
        }
    }

    private func exportConfiguration() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.inchspaceBackup]
        panel.canCreateDirectories = true
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        panel.nameFieldStringValue = "inchspace-\(formatter.string(from: Date())).\(ConfigurationBackup.fileExtension)"
        panel.title = "导出所选配置"
        let selection = exportSelection
        isBusy = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else {
                isBusy = false
                return
            }
            Task {
                defer { isBusy = false }
                do {
                    let document = try coordinator.snapshot(repository: repository, preferences: preferences, sections: selection)
                    let data = try document.encoded()
                    try await Task.detached(priority: .userInitiated) {
                        try ConfigurationBackup.writeData(data, to: url)
                    }.value
                    showMessage("配置已导出", severity: .success, "\(document.sectionNames)\n已保存到 \(url.path)")
                } catch {
                    showMessage("导出失败", error.localizedDescription)
                }
            }
        }
    }

    private func applyImport(_ document: ConfigurationBackup, selection: Set<ConfigurationBackup.Section>) {
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try coordinator.importConfiguration(document, repository: repository, preferences: preferences, sections: selection)
            let names = ConfigurationBackup.Section.allCases.filter(result.sections.contains).map(\.title).joined(separator: "、")
            var summary = "已导入\(names)。"
            if result.sections.contains(.library) { summary += "启动台共 \(result.itemCount) 项。" }
            if result.needsAuthorizationCount > 0 {
                summary += "\n\(result.needsAuthorizationCount) 个程序或目录入口需要检查或重新授权。打开入口时可重新选择目标。"
            }
            summary += "\n导入前的恢复备份：\(result.recoveryURL.path)"
            showMessage("配置已导入", severity: .success, summary)
        } catch {
            showMessage("导入失败", error.localizedDescription)
        }
    }

    private func revealRecoveryDirectory() {
        do {
            try FileManager.default.createDirectory(at: coordinator.recoveryDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([coordinator.recoveryDirectory])
        } catch {
            showMessage("无法打开恢复备份", error.localizedDescription)
        }
    }

    private func showMessage(_ title: String, severity: AppSeverity = .error, _ detail: String) {
        messageSeverity = severity
        messageTitle = title
        message = detail
    }

    private struct ImportPreview: Identifiable {
        let id = UUID()
        let document: ConfigurationBackup
        let fileName: String
    }
}

private struct BackupSectionChoices: View {
    let available: Set<ConfigurationBackup.Section>
    @Binding var selection: Set<ConfigurationBackup.Section>

    var body: some View {
        ForEach(ConfigurationBackup.Section.allCases.filter(available.contains)) { item in
            Toggle(isOn: Binding(get: { selection.contains(item) }, set: { enabled in
                if enabled { selection.insert(item) } else { selection.remove(item) }
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.headline)
                    Text(item.detail).font(.callout).foregroundStyle(.secondary)
                }
            }.toggleStyle(.checkbox)
        }
    }
}

private struct ConfigurationImportPreview: View {
    let document: ConfigurationBackup
    let fileName: String
    let localLibrary: LaunchpadLibrary
    @Binding var selection: Set<ConfigurationBackup.Section>
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AppFeatureTitle("导入配置预览", subtitle: fileName, subtitleLineLimit: 1)
                .help(fileName)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent("导出时间", value: document.exportedAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("来源版本", value: document.appVersion)
                    Divider()
                    BackupSectionChoices(available: document.sections, selection: $selection)
                    Text("只替换勾选的分区，其余本机设置保持不变。确认后会先保存恢复备份，备份失败则停止导入。")
                        .foregroundStyle(.secondary)
                    Divider()
                    if selection.contains(.layout), let layout = document.layout {
                        LabeledContent("收藏工具", value: "\(PinnedTools(rawValue: layout.pinnedTools).destinations.count) 个")
                        LabeledContent("总览工具列表", value: layout.showsFavorites ? "收藏" : "最近使用")
                        LabeledContent("总览显示", value: OverviewModules(rawValue: layout.overviewModules).visible.map(\.title).joined(separator: "、"))
                    }
                    if selection.contains(.tools), let tools = document.tools {
                        LabeledContent("归档浏览模式", value: tools.archiveLayout == ArchiveBrowserLayout.list.rawValue ? "列表" : "图标")
                        LabeledContent("桌面宠物", value: "\(PetSize(rawValue: tools.petSize)?.title ?? "") · 气泡 \(tools.bubbleSeconds) 秒")
                        LabeledContent("AI 对话侧栏", value: tools.chatSidebarVisible ? "显示" : "隐藏")
                    }
                    if selection.contains(.preferences) {
                        LabeledContent("打开后隐藏窗口", value: document.preferences.hidesAfterOpen ? "开启" : "关闭")
                        LabeledContent("窗口位置", value: document.preferences.windowPosition.title)
                    }
                    if selection.contains(.library) {
                        let library = document.library
                        let unverifiedItems = ConfigurationImportCoordinator.preparedLibrary(library, local: localLibrary).items.filter { !$0.isAvailable }
                        Label("替换当前启动台 · \(localLibrary.items.count) 项 → \(library.items.count) 项", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                        Text("备份中没有的现有入口将移除。实际应用和文件会保留。程序与目录入口可能需要重新授权。")
                        ForEach(LaunchItemCategory.allCases) { category in
                            LabeledContent(category.title, value: "\(library.items.filter { $0.category == category }.count) 个")
                        }
                        LabeledContent("分组", value: "\(library.groups.count) 个")
                        if !unverifiedItems.isEmpty {
                            Divider()
                            Text("\(unverifiedItems.count) 个入口需要检查或重新授权").font(.headline)
                            ForEach(unverifiedItems.prefix(12)) { item in
                                Text("\(item.category.title) · \(item.name)").lineLimit(2)
                            }
                            if unverifiedItems.count > 12 { Text("另有 \(unverifiedItems.count - 12) 个入口") }
                            Text("预览不会访问这些目标或请求目录权限。导入后可通过打开入口重新选择目标。")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("不会自动打开入口、执行任务或绑定快捷键。").foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(16)
                .appSurface()
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("备份当前配置并导入", action: confirm)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(selection.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560, height: 480)
    }
}
