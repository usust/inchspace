import SwiftUI

struct ArchiveExclusionSheet: View {
    @ObservedObject var model: ArchiveViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [URL]
    @State private var extensions: String
    @State private var keywords: String
    @State private var maximumMB: String
    @State private var error: String?
    @State private var saving = false

    init(model: ArchiveViewModel) {
        self.model = model
        let config = model.state.configuration
        _folders = State(initialValue: config.exclusions)
        _extensions = State(initialValue: config.exclusionRules?.extensions.joined(separator: ", ") ?? "")
        _keywords = State(initialValue: config.exclusionRules?.keywords.joined(separator: ", ") ?? "")
        _maximumMB = State(initialValue: config.exclusionRules?.maxBytes.map { String($0 / 1_000_000) } ?? "")
    }

    var body: some View {
        AppEditorSheet("归档排除规则", width: 520) {
            Form {
                Section {
                    Text("匹配任一规则的项目仍可浏览，整理时会保留原位置，也不会把这些项目的名称或内容发送给模型。移除规则后，下次整理将重新纳入。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Section("排除文件夹及其全部内容") {
                    ForEach(folders, id: \.self) { folder in
                        HStack {
                            Label(folder.path.replacingOccurrences(of: (model.workspace?.url.path ?? "") + "/", with: ""), systemImage: "folder")
                                .lineLimit(1).truncationMode(.middle).help(folder.path)
                            Spacer()
                            Button("移除", systemImage: "minus.circle") { folders.removeAll { $0 == folder } }
                                .labelStyle(.iconOnly).accessibilityLabel("移除 \(folder.lastPathComponent)")
                        }
                    }
                    Button("添加子文件夹…", systemImage: "folder.badge.plus", action: addFolders)
                }
                Section("排除文件 · 多项可用逗号分隔，不区分大小写") {
                    TextField("扩展名", text: $extensions, prompt: Text("pdf, zip, tar.gz"))
                    TextField("文件名包含", text: $keywords, prompt: Text("合同, 内部, private"))
                    TextField("文件大于 (MB)", text: $maximumMB, prompt: Text("留空表示不限制"))
                }
            }.formStyle(.grouped).frame(height: 350)
        } footer: {
            if let error { Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true) }
            Spacer()
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("保存规则") {
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        let rules = try ArchiveExclusionRules.parse(extensions: extensions, keywords: keywords, maximumMB: maximumMB)
                        try await model.updateExclusions(directories: folders, rules: rules)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }.keyboardShortcut(.defaultAction).disabled(!model.canInspectWorkspace)
        }.disabled(saving).interactiveDismissDisabled(saving)
    }

    private func addFolders() {
        guard let root = model.workspace?.url else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = root
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "排除"
        guard panel.runModal() == .OK else { return }
        error = nil
        for selected in panel.urls {
            guard let folder = try? ArchiveFileSystem.physicalFolder(selected), folder.path != root.path, ArchiveFileSystem.contains(folder, in: root) else {
                error = "只能排除整理目录内的子文件夹。"
                continue
            }
            if !folders.contains(where: { $0.path == folder.path }) { folders.append(folder) }
        }
    }
}
