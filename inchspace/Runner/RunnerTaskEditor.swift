import AppKit
import SwiftUI

struct RunnerTaskEditorRequest: Identifiable {
    let id = UUID()
    let task: RunnerTask?
    var initialGroupID: UUID?

    var initialDraft: RunnerTask {
        task ?? RunnerTask(name: "", command: "", workingDirectoryPath: "", launchMode: .temporary,
                           environment: [], groupID: initialGroupID)
    }

    @MainActor
    func save(_ draft: RunnerTask, to store: RunnerStore) {
        if let task {
            var updated = draft
            updated.id = task.id
            store.update(updated)
        } else {
            store.add(draft)
        }
    }
}

struct RunnerTaskEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RunnerTask
    @State private var webAddress: String
    @State private var errorMessage: String?
    private let onSave: (RunnerTask) throws -> Void
    private let groups: [RunnerTaskGroup]
    private let store: RunnerStore
    private let isEditing: Bool

    init(request: RunnerTaskEditorRequest, store: RunnerStore) {
        self.store = store
        let task = request.initialDraft
        isEditing = request.task != nil
        groups = store.taskGroups
        _draft = State(initialValue: task)
        _webAddress = State(initialValue: task.webURL?.absoluteString ?? task.port.map(String.init) ?? "")
        onSave = { draft in
            var task = draft
            task.id = request.task?.id ?? draft.id
            try store.saveTask(task, editing: request.task != nil)
        }
    }

    var body: some View {
        AppEditorSheet(isEditing ? "编辑任务" : "新建任务", width: AppTokens.sheetWide, tool: .runner) {
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                    HStack(alignment: .top, spacing: AppTokens.rowGap) {
                        field("名称", hint: "例如：我的 API 服务") {
                            TextField("我的 API 服务", text: $draft.name).textFieldStyle(.roundedBorder)
                        }
                        if !groups.isEmpty {
                            field("分组", hint: "选择任务在运行中心所属的分组") {
                                RunnerGroupPicker(groups: groups, selection: $draft.groupID)
                                    .frame(maxWidth: .infinity)
                            }
                            .frame(width: 180, alignment: .leading)
                        }
                    }
                    field("运行内容", hint: "填写项目原本使用的启动命令；运行时不会显示终端窗口。") {
                        TextField("例如：go run main.go", text: $draft.command)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }
                    field("项目位置", hint: "命令会在此文件夹中执行，也可以直接填写该文件夹内的可执行程序名称。") {
                        HStack {
                            Text(draft.workingDirectoryPath.isEmpty ? "尚未选择" : draft.workingDirectoryPath)
                                .foregroundStyle(draft.workingDirectoryPath.isEmpty ? .secondary : .primary)
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).frame(height: 30)
                                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: AppTokens.radiusControl))
                            Button("选择…", action: selectDirectory).buttonStyle(WorkspaceOutlineButtonStyle())
                        }
                    }
                    pythonSelection
                    field("网页地址（可选）", hint: "留空时从启动日志识别本机网址，也可以指定端口或完整的 HTTP、HTTPS 网址。") {
                        TextField("自动识别，也可填写 8080 或 https://localhost:8443/app", text: $webAddress)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Picker("启动方式", selection: $draft.launchMode) {
                            ForEach(RunnerLaunchMode.allCases) { mode in Text(mode.title).tag(mode) }
                        }.pickerStyle(.segmented)
                        Text(draft.launchMode.detail).font(.callout).foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("环境变量").font(.headline)
                            Text("可选").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("添加", systemImage: "plus") {
                                draft.environment.append(RunnerEnvironmentVariable())
                            }.buttonStyle(.borderless)
                        }
                        ForEach($draft.environment) { $variable in
                            HStack {
                                TextField("名称", text: $variable.key).textFieldStyle(.roundedBorder)
                                TextField("值", text: $variable.value).textFieldStyle(.roundedBorder)
                                Button(role: .destructive) {
                                    draft.environment.removeAll { $0.id == variable.id }
                                } label: { Image(systemName: "minus.circle.fill") }
                                .buttonStyle(.borderless).help("移除变量").accessibilityLabel("移除变量")
                            }
                        }
                    }

                    if let errorMessage {
                        AppBanner(errorMessage, severity: .error)
                    }
                }
                .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.cardPadding)
            }
            .frame(height: 360)
        } footer: {
            Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("保存", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }

    private var pythonSelection: some View {
        let environments = store.pythonStore?.environments ?? []
        let missing = draft.pythonEnvironmentID != nil && (try? store.pythonEnvironment(for: draft)) == nil
        return VStack(alignment: .leading, spacing: 5) {
            Picker("Python 环境", selection: $draft.pythonEnvironmentID) {
                Text("不绑定 · 沿用系统环境").tag(UUID?.none)
                if let id = draft.pythonEnvironmentID, !environments.contains(where: { $0.id == id }) {
                    Text("已移除的环境").tag(Optional(id))
                }
                ForEach(environments) { item in
                    Text("\(item.name) · \(item.path)").lineLimit(1).truncationMode(.middle).tag(Optional(item.id))
                }
            }
            .onChange(of: draft.pythonEnvironmentID) { _, id in
                draft.pythonEnvironmentPath = environments.first { $0.id == id }?.path
            }
            if missing {
                Text("环境已移除、更换目录或不可用。请先取消绑定，再重新选择有效环境。")
                    .font(.callout).foregroundStyle(.red)
            } else if draft.pythonEnvironmentID != nil {
                Text("在任务的项目位置运行，优先使用所选环境的 bin 目录，并设置 VIRTUAL_ENV。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if environments.isEmpty {
                Text("可先在“Python 环境”中登记虚拟环境。").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func field<Content: View>(_ title: String, hint: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.body.weight(.medium))
            content()
        }
        .help(hint)
    }

    private func selectDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择项目位置"
        panel.prompt = "选择"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                draft.workingDirectoryPath = url.path
                draft.workingDirectoryBookmark = try SecurityScopedBookmarkService.makeWritableBookmark(for: url)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func save() {
        guard !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !draft.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !draft.workingDirectoryPath.isEmpty else {
            errorMessage = RunnerError.invalidTask.localizedDescription
            return
        }
        draft.environment.removeAll { $0.key.trimmingCharacters(in: .whitespaces).isEmpty }
        let address = webAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(address).flatMap { (1...65535).contains($0) ? $0 : nil }
        let url = RunnerWebAddress.httpURL(address)
        guard address.isEmpty || port != nil || url != nil else {
            errorMessage = "请输入 1 到 65535 之间的端口，或完整的 HTTP、HTTPS 网址。"
            return
        }
        draft.port = port
        draft.webURL = url
        do { draft.pythonEnvironmentPath = try store.pythonEnvironment(for: draft)?.path }
        catch { errorMessage = error.localizedDescription; return }
        do { try onSave(draft) }
        catch { errorMessage = "任务未保存，草稿已保留。\(error.localizedDescription)"; return }
        dismiss()
    }
}
