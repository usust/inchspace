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
    let service: EnvironmentVariableService
    let onSave: (String, String, URL?, Bool) -> Void
    let onCancel: () -> Void
    @State private var name: String
    @State private var value: String
    @State private var destination: Destination = .automatic
    @State private var exportToPath: Bool
    @FocusState private var focusedField: Field?

    private enum Field { case name, value }
    private let templates = ["JAVA_HOME", "ANDROID_HOME", "GOPATH", "GRADLE_HOME", "MAVEN_HOME"]

    init(
        variable: EnvironmentVariable?,
        source: EnvironmentVariableSource? = nil,
        service: EnvironmentVariableService,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String, String, URL?, Bool) -> Void
    ) {
        self.variable = variable
        self.source = source
        self.service = service
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: variable?.name ?? "")
        _value = State(initialValue: source?.value ?? variable?.effectiveValue ?? "")
        _exportToPath = State(initialValue: source?.isExportedToPath ?? false)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isNameValid: Bool { EnvironmentVariableService.isValidVariableName(trimmedName) }

    var body: some View {
        Group {
            if variable == nil {
                AppEditorSheet("新建环境变量") { fields.frame(height: 320) } footer: { actions }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text("编辑 \(name)").font(.title2.weight(.semibold)).padding(AppTokens.cardPadding)
                    fields
                    Divider()
                    HStack { Spacer(); actions }.padding(AppTokens.cardPadding)
                }
            }
        }
        .preference(key: UnsavedInlineEdits.self, value: variable != nil && (
            value != (source?.value ?? variable?.effectiveValue ?? "") || exportToPath != (source?.isExportedToPath ?? false)
        ))
        .onAppear { focusedField = variable == nil ? .name : .value }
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
                    TextField("变量值", text: $value)
                        .focused($focusedField, equals: .value)
                    Button("选择目录…") { chooseDirectory() }
                }
            }

            Section("保存位置") {
                Picker("配置文件", selection: $destination) {
                    ForEach(Destination.allCases) { Text($0.title).tag($0) }
                }
                .disabled(variable != nil)
                LabeledContent("目标文件", value: destination == .automatic
                               ? (source?.displayName ?? "~/.zprofile")
                               : destination.title)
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
            Button("取消") { onCancel() }
                .keyboardShortcut(.cancelAction)
            Button("保存并应用") { onSave(trimmedName, value, destinationURL, exportToPath) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!isNameValid)
                .help("已运行的外部终端需重新加载配置。")
    }


    private var destinationURL: URL? {
        switch destination {
        case .automatic: nil
        case .zprofile: service.homeDirectory.appending(path: ".zprofile")
        case .zshrc: service.homeDirectory.appending(path: ".zshrc")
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
