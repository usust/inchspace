import AppKit
import SwiftUI

struct EnvironmentEditorView: View {
    enum Destination: String, CaseIterable, Identifiable {
        case automatic
        case zprofile
        case zshrc

        var id: String { rawValue }
        var title: String {
            switch self {
            case .automatic: "自动选择"
            case .zprofile: "~/.zprofile"
            case .zshrc: "~/.zshrc"
            }
        }
    }

    let variable: EnvironmentVariable?
    let source: EnvironmentVariableSource?
    @ObservedObject var model: EnvironmentVariableViewModel
    let onSave: (String, String, URL?, Bool, EnvironmentWritePreview?) -> Void
    let onCancel: () -> Void
    @State private var name: String
    @State private var value: String
    @State private var destination: Destination = .automatic
    @State private var exportToPath: Bool
    @State private var revealed = false
    @State private var replacement: EnvironmentWritePreview?
    @FocusState private var focusedField: Field?

    private enum Field { case name, value }
    private let templates = ["JAVA_HOME", "ANDROID_HOME", "GOPATH", "GRADLE_HOME", "MAVEN_HOME"]

    init(
        variable: EnvironmentVariable?,
        source: EnvironmentVariableSource? = nil,
        model: EnvironmentVariableViewModel,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String, String, URL?, Bool, EnvironmentWritePreview?) -> Void
    ) {
        self.variable = variable
        self.source = source
        self.model = model
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: variable?.name ?? "")
        let draft = variable.flatMap { model.drafts[EnvironmentBatchDefinition(name: $0.name, file: source?.fileURL)] }
        _value = State(initialValue: draft?.value ?? source?.value ?? variable?.effectiveValue ?? "")
        _exportToPath = State(initialValue: draft?.exportToPath ?? source?.isExportedToPath ?? false)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isNameValid: Bool { EnvironmentVariableService.isValidVariableName(trimmedName) }
    private var preview: EnvironmentWritePreview { model.writePreview(name: trimmedName, destination: destinationURL) }

    var body: some View {
        Group {
            if variable == nil {
                AppEditorSheet("新建环境变量") { fields.frame(height: 380) } footer: { actions }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text("编辑 \(name)").font(.title2.weight(.semibold)).padding(AppTokens.cardPadding)
                    fields
                    Divider()
                    HStack { Spacer(); actions }.padding(AppTokens.cardPadding)
                }
            }
        }
        .onChange(of: EnvironmentVariableViewModel.Draft(value: value, exportToPath: exportToPath)) { _, draft in
            if let variable, let source { model.updateDraft(draft, name: variable.name, source: source) }
        }
        .onChange(of: name) { _, _ in revealed = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in revealed = false }
        .task(id: revealed) {
            guard revealed else { return }
            do { try await Task.sleep(for: .seconds(15)); revealed = false } catch { }
        }
        .onDisappear { revealed = false }
        .onAppear { focusedField = variable == nil ? .name : .value }
        .confirmationDialog("更新 \(preview.targetLabel) 中的 \(trimmedName)？", isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } }), titleVisibility: .visible, presenting: replacement) { approved in
            Button("替换并保存") { onSave(trimmedName, value, destinationURL, exportToPath, approved) }
            Button("取消", role: .cancel) {}
        } message: { approved in
            let conflict = model.draftNeedsReview(name: trimmedName, preview: approved)
            Text((conflict ? "创建草稿后，变量的定义或来源有变化。保存会按最新来源写入草稿。\n" : "") + approved.consequence)
        }
    }

    private var fields: some View {
        Form {
            Section("变量") {
                HStack {
                    TextField("变量名称", text: $name)
                        .focused($focusedField, equals: .name)
                        .disabled(variable != nil)
                    if variable == nil {
                        Menu("常用名称") {
                            ForEach(templates, id: \.self) { template in
                                Button(template) { name = template; focusedField = .value }
                            }
                        }
                        .fixedSize()
                    }
                }
                if !name.isEmpty, !isNameValid {
                    Label("名称只能包含字母、数字和下划线，且不能以数字开头", systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.red)
                }
                HStack {
                    let sensitive = model.isPrivate(trimmedName)
                    Group {
                        if sensitive && !revealed { SecureField("变量值", text: $value) }
                        else { TextField("变量值", text: $value) }
                    }.focused($focusedField, equals: .value)
                    if sensitive {
                        Button(revealed ? "隐藏" : "显示 15 秒", systemImage: revealed ? "eye.slash" : "eye") { revealed.toggle() }
                            .labelStyle(.iconOnly).help(revealed ? "隐藏变量值" : "显示变量值 15 秒")
                    } else {
                        Button("选择目录…") { chooseDirectory() }
                    }
                }
            }

            Section("保存位置") {
                if variable == nil {
                    Picker("配置文件", selection: $destination) {
                        ForEach(Destination.allCases) { Text($0.title).tag($0) }
                    }
                }
                LabeledContent("目标文件", value: preview.targetLabel)
                if model.draftNeedsReview(name: trimmedName, preview: preview) {
                    Label("草稿创建后来源有变化，保存前请核对。", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if isNameValid {
                    Text(preview.consequence).font(.callout).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(preview.willBeOverridden ? Color.orange : Color.secondary)
                }
            }

            Section("终端命令") {
                Toggle("同时加入 PATH", isOn: $exportToPath)
                    .disabled(trimmedName == "PATH")
                    .help("允许直接运行该目录内的命令。")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var actions: some View {
            Button("取消") {
                if let variable, let source { model.updateDraft(nil, name: variable.name, source: source) }
                onCancel()
            }
                .keyboardShortcut(.cancelAction)
            Button("保存") {
                if preview.replacedCount > 1 || (variable == nil && preview.replacedCount > 0) || model.draftNeedsReview(name: trimmedName, preview: preview) { replacement = preview }
                else { onSave(trimmedName, value, destinationURL, exportToPath, nil) }
            }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!isNameValid)
                .help("保存只更新配置文件和寸空间环境，不会向终端发送命令。")
    }


    private var destinationURL: URL? {
        switch destination {
        case .automatic: nil
        case .zprofile: model.service.homeDirectory.appending(path: ".zprofile")
        case .zshrc: model.service.homeDirectory.appending(path: ".zshrc")
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url { value = url.path }
    }
}
