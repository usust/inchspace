import AppKit
import SwiftUI

/// Only an explicitly saved target may start a CLI query. Draft edits never trigger reads.
nonisolated enum PetDeveloperTarget: Equatable, Sendable {
    case git(Data)
    case docker(String)
    case actions(String)

    static func key(_ kind: PetAlertKind) -> String { "desktopPet.developer.\(kind.rawValue)" }

    static func isLocalProject(_ url: URL) -> Bool {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true else { return false }
        return FileManager.default.fileExists(atPath: url.appending(path: ".git").path)
    }

    static func load(_ kind: PetAlertKind, defaults: UserDefaults) -> Self? {
        if kind == .git, let bookmark = defaults.data(forKey: key(kind)) { return .git(bookmark) }
        guard let name = defaults.string(forKey: key(kind)) else { return nil }
        return named(kind, value: name)
    }

    static func named(_ kind: PetAlertKind, value: String) -> Self? {
        guard value.utf8.count <= 255, !value.contains("..") else { return nil }
        switch kind {
        case .docker where value.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil:
            return .docker(value)
        case .githubActions where value.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9-]{0,38}\/[a-zA-Z0-9_.][a-zA-Z0-9_.-]{0,99}/#) != nil:
            guard !value.hasSuffix("/."), !value.contains("-/") else { return nil }
            return .actions(value)
        default: return nil
        }
    }

    var interval: Duration {
        switch self { case .git: .seconds(60); case .docker: .seconds(30); case .actions: .seconds(120) }
    }

    var errorHint: String {
        switch self {
        case .git: "无法检查项目，请确认已安装 Git，或重新选择受信任的仓库根目录。"
        case .docker: "无法读取容器状态，请检查本机 Docker、默认套接字和容器名称。"
        case .actions: "无法读取工作流，请检查网络、GitHub CLI 登录状态和仓库权限。"
        }
    }
}

extension PetAlertSink {
    func saveDeveloperName(_ value: String, for kind: PetAlertKind) -> Bool {
        guard kind == .docker || kind == .githubActions,
              value.isEmpty || PetDeveloperTarget.named(kind, value: value) != nil else { return false }
        let key = PetDeveloperTarget.key(kind)
        if value.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(value, forKey: key) }
        restart(kind)
        return true
    }
}

struct PetDeveloperOptions: View {
    let kind: PetAlertKind
    @ObservedObject var sink: PetAlertSink
    @State private var input = ""
    @State private var saved = ""
    @State private var error: String?

    var body: some View {
        switch kind {
        case .servers:
            Button("打开服务器") { sink.open(.servers) }.buttonStyle(.link).font(.callout)
        case .serviceReady, .portConflict, .dependencyInstall:
            HStack {
                Text("仅识别运行中心的本机任务。").foregroundStyle(.secondary)
                Button("打开运行中心") { sink.open(.runner) }.buttonStyle(.link)
            }.font(.callout)
        case .pythonReady:
            Button("打开 Python 环境") { sink.open(.pythonEnvironments) }.buttonStyle(.link).font(.callout)
        case .git, .docker, .githubActions:
            VStack(alignment: .leading, spacing: 5) {
                if kind == .git {
                    Text("每分钟检查一次 Git 状态，仅选择受信任的本机项目。")
                    HStack {
                        if !saved.isEmpty { Text(saved).lineLimit(1).truncationMode(.middle).help(saved) }
                        Button("选择项目…", action: chooseProject).buttonStyle(.link)
                        clearButton
                    }
                } else {
                    Text(kind == .docker ? "每 30 秒检查指定的本机容器。" : "每 2 分钟使用已登录的 gh 联网查询该 GitHub 仓库。")
                    HStack {
                        TextField(kind == .docker ? "容器名称" : "owner/repo", text: $input)
                            .textFieldStyle(.roundedBorder).onSubmit(saveName)
                            .accessibilityIdentifier("desktopPet.developer.\(kind.rawValue)")
                        Button("保存", action: saveName).disabled(input == saved)
                        clearButton
                    }
                    if !saved.isEmpty, input != saved { Text("当前监测 · \(saved)").lineLimit(1) }
                }
                if let error { Text(error).foregroundStyle(.orange) }
            }
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .onAppear {
                if kind == .git, let bookmark = sink.defaults.data(forKey: key) {
                    saved = (try? SecurityScopedBookmarkService.resolve(bookmark))?.path ?? "位置不可用"
                } else { saved = sink.defaults.string(forKey: key) ?? "" }
                input = saved
            }
            .onChange(of: sink.defaults.string(forKey: key)) { _, name in
                guard kind != .git else { return }
                if input == saved { input = name ?? "" }
                saved = name ?? ""
            }
        default: EmptyView()
        }
    }

    private var key: String { PetDeveloperTarget.key(kind) }

    @ViewBuilder private var clearButton: some View {
        if !saved.isEmpty {
            Button("清除") {
                sink.defaults.removeObject(forKey: key)
                apply("")
            }.buttonStyle(.link)
        }
    }

    private func apply(_ value: String) {
        error = nil
        saved = value
        input = value
        sink.restart(kind)
    }

    private func saveName() {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, sink.saveDeveloperName(name, for: kind) else {
            error = kind == .docker ? "请填写单个容器名称。" : "请按 owner/repo 格式填写仓库名称。"
            return
        }
        error = nil
        saved = name
        input = name
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "选择受信任的 Git 仓库根目录。寸空间会在这里定期运行 git status。"
        panel.prompt = "选择"
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            guard PetDeveloperTarget.isLocalProject(url) else {
                error = "请选择包含 .git 的本机仓库根目录。"
                return
            }
            do {
                sink.defaults.set(try SecurityScopedBookmarkService.makeBookmark(for: url), forKey: key)
                apply(url.path)
            } catch { self.error = "无法保存该项目的位置，请重新选择。" }
        }
    }
}
