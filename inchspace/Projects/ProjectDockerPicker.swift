import SwiftUI

extension ProjectDockerContainer {
    private var status: (String, AppSeverity) {
        switch (state, health) {
        case ("running", "healthy"): ("运行中 · 健康", .success)
        case ("running", "starting"): ("等待健康检查", .pending)
        case ("running", "unhealthy"): ("健康检查失败", .error)
        case ("running", _): ("运行中", .success)
        case ("exited", _): ("已停止", .neutral)
        case ("created", _): ("未启动", .neutral)
        case ("paused", _): ("已暂停", .warning)
        case ("restarting", _): ("重启中", .inProgress)
        case ("removing", _): ("移除中", .warning)
        case ("dead", _): ("容器异常", .error)
        default: ("状态未知", .unknown)
        }
    }

    var stateTitle: String { status.0 }
    var severity: AppSeverity { status.1 }
}

struct ProjectDockerPicker: View {
    @Binding var selection: [String]
    let client: any ProjectDockerClient
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var refreshID = 0
    @State private var result: Result<[ProjectDockerContainer], Error>?

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                LocalToolSearchField(prompt: "筛选容器名称", text: $query, findTitle: "搜索 Docker 容器",
                                     onCancel: { if query.isEmpty { dismiss() } else { query = "" } }, onSubmit: {})
                Spacer()
                Text("已选 \(selection.count) 个").foregroundStyle(.secondary).monospacedDigit()
                Button("刷新", systemImage: "arrow.clockwise") { refreshID += 1 }
                    .disabled(result == nil).help("重新读取本机 Docker 容器")
            }
            switch result {
            case nil:
                ProgressView("正在读取本机容器…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .success(let containers):
                rows(containers)
            case .failure(let error):
                AppBanner(error.localizedDescription, severity: .warning)
                if !selection.isEmpty { rows([], offline: true) }
                else { Spacer() }
            }
        }
        .task(id: refreshID) {
            result = nil
            do {
                let containers = try await client.list()
                guard !Task.isCancelled else { return }
                result = .success(containers)
            } catch {
                guard !Task.isCancelled else { return }
                query = ""
                result = .failure(error)
            }
        }
    }

    @ViewBuilder private func rows(_ containers: [ProjectDockerContainer], offline: Bool = false) -> some View {
        let names = Set(containers.map(\.name))
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = { (name: String) in term.isEmpty || name.localizedCaseInsensitiveContains(term) }
        let missing = selection.filter { !names.contains($0) && matches($0) }
        let visible = containers.filter { matches($0.name) }
        if containers.isEmpty && selection.isEmpty {
            ContentUnavailableView("本机还没有容器", systemImage: "shippingbox",
                                   description: Text("请先在 Docker 中创建容器，再刷新列表。"))
        } else if visible.isEmpty && missing.isEmpty {
            ContentUnavailableView("没有匹配的容器", systemImage: "magnifyingglass")
        } else {
            List {
                ForEach(missing, id: \.self) { name in
                    row(name, title: offline ? "状态未知" : "未找到", severity: offline ? .unknown : .warning)
                }
                ForEach(visible) { container in
                    row(container.name, title: container.stateTitle, severity: container.severity)
                }
            }.listStyle(.inset)
        }
    }

    private func row(_ name: String, title: String, severity: AppSeverity) -> some View {
        HStack {
            Toggle(isOn: isSelected(name)) {
                Text(name).lineLimit(1).truncationMode(.middle)
            }.toggleStyle(.checkbox)
            Spacer()
            AppStatusBadge(title, severity: severity).fixedSize()
        }.padding(.vertical, 3).help(name)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }

    func isSelected(_ name: String) -> Binding<Bool> {
        Binding(get: { selection.contains(name) }, set: { selected in
            if selected {
                if !selection.contains(name) { selection.append(name) }
            } else {
                selection.removeAll { $0 == name }
            }
        })
    }
}
