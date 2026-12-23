import SwiftUI

struct ProjectDockerSummary: View {
    let names: [String]
    let client: any ProjectDockerClient
    let busy: Bool
    let uses: [ProjectStopPlan.Container]
    @State private var status: [String: ProjectDockerContainer] = [:]
    @State private var error: String?
    @State private var loading = true
    @State private var refresh = 0

    private struct Request: Equatable {
        let names: [String]
        let busy: Bool
        let refresh: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Label("Docker 容器", systemImage: "shippingbox").font(.headline)
                Text("启动前检查").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("刷新容器状态", systemImage: "arrow.clockwise") { refresh += 1 }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("刷新容器状态").disabled(loading || busy)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            ForEach(names, id: \.self) { name in
                let container = status[name]
                let entry = uses.first { $0.use.name == name }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.body.monospaced()).lineLimit(1).truncationMode(.middle).help(name)
                        if let entry, !busy, !loading, let container, container.state == "running" {
                            Text(entry.use.matches(container) ? entry.explanation : "运行实例已变更，保留")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if loading || busy {
                        AppStatusBadge("更新中", severity: .inProgress).fixedSize()
                    } else if let container {
                        AppStatusBadge(container.stateTitle, severity: container.severity).fixedSize()
                    } else {
                        AppStatusBadge(error == nil ? "未找到" : "状态未知", severity: error == nil ? .warning : .unknown).fixedSize()
                    }
                }
            }
        }
        .padding(AppTokens.rowGap).appSurface()
        .task(id: Request(names: names, busy: busy, refresh: refresh)) {
            error = nil
            loading = !busy
            guard !busy else { return }
            do {
                var latest: [String: ProjectDockerContainer] = [:]
                for name in names {
                    try Task.checkCancellation()
                    if let item = try await client.inspect(name), item.name == name { latest[name] = item }
                }
                guard !Task.isCancelled else { return }
                status = latest
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                status = [:]
            }
            loading = false
        }
    }
}

struct ProjectStopReview: View {
    let plan: ProjectStopPlan
    var title: String?
    let perform: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var summary: String {
        if plan.containers.isEmpty { return "只停止本次项目启动的命令。已打开的应用、目录和网站会保留。" }
        if plan.runs.isEmpty && !plan.containers.contains(where: \.willStop) {
            return "只结束本项目对容器的使用，容器会继续运行。"
        }
        let order = plan.runs.isEmpty ? "停止前会重新核对容器。" : "先等待本次启动的命令退出，再按清单核对容器。"
        return order + "手动重启或同名重建的容器会保留。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("停止“\(title ?? plan.project.name)”？").font(.title2.bold()).lineLimit(1).truncationMode(.middle)
            Text(summary).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    ForEach(plan.runs) { run in
                        row(run.name, symbol: "terminal", detail: "\(run.launchMode.title) · 停止")
                    }
                    if !plan.runs.isEmpty && !plan.containers.isEmpty { Divider() }
                    ForEach(plan.containers) { entry in
                        row(entry.use.name, symbol: "shippingbox", detail: entry.explanation)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .contain).accessibilityLabel("停止清单")
            }.frame(maxHeight: 250)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认停止项目", role: .destructive, action: perform).buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 540)
    }

    private func row(_ name: String, symbol: String, detail: String) -> some View {
        HStack {
            Label(name, systemImage: symbol).lineLimit(1).truncationMode(.middle).help(name)
            Spacer()
            Text(detail).foregroundStyle(.secondary).fixedSize()
        }.accessibilityElement(children: .combine)
    }
}
