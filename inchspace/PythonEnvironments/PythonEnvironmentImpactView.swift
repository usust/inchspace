import SwiftUI

/// A context menu may refer to rows outside the main selection. Keep its
/// original set, and never silently narrow the operation after a filter change.
struct PythonEnvironmentReview: Identifiable {
    enum Purpose { case inspect, remove }

    let id = UUID()
    let impact: PythonEnvironmentImpact
    let purpose: Purpose
    let fromContextMenu: Bool

    func matches(selection: Set<UUID>, visible: Set<UUID>) -> Bool {
        (fromContextMenu || impact.ids == selection) && impact.ids.isSubset(of: visible)
    }

    func canConfirm(acknowledged: Bool) -> Bool {
        purpose == .remove && impact.canRemove && (!impact.requiresAcknowledgement || acknowledged)
    }

    var summary: String {
        let tasks = impact.tasksUnknown ? "绑定任务未知" : "绑定 \(impact.taskCount) 个任务"
        let projects = impact.requiresAcknowledgement ? "关联项目总数未知" : "关联 \(impact.projectCount) 个项目"
        return "\(impact.rows.count) 个环境 · \(tasks) · \(projects)"
    }

    var projectSummary: String {
        if impact.projectsUnknown { return "项目库无法读取，无法核对直接关联和经任务关联的项目。" }
        if impact.tasksUnknown { return "直接关联 \(impact.directProjectCount) 个项目。任务库无法读取，无法核对经任务关联的项目。" }
        return "直接关联 \(impact.directProjectCount) 个项目，经任务关联 \(impact.indirectProjectCount) 个，其中 \(impact.startupProjectCount) 个将任务设为启动项。项目总数已去重。"
    }
}

struct PythonEnvironmentImpactView: View {
    let review: PythonEnvironmentReview
    let close: () -> Void
    let confirm: (Bool) -> Void
    @State private var acknowledged = false

    private var impact: PythonEnvironmentImpact { review.impact }
    private var removing: Bool { review.purpose == .remove }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            AppFeatureTitle(removing ? "移除环境登记前核对关联" : "环境关联与移除影响",
                            subtitle: review.summary, tool: .pythonEnvironments)
            scope
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    ForEach(impact.rows) { row in
                        if row.id != impact.rows.first?.id { Divider() }
                        environment(row)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
            }
            .appSurface().accessibilityLabel("所选环境的任务和项目关联")
            .accessibilityIdentifier("python.impact.rows")
            Label("移除登记会保留环境目录、已安装模块和运行中的进程。项目中的环境关联将失效，绑定的任务下次启动前需重新选择环境。",
                  systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if removing && !impact.canRemove {
                Label(impact.blocksLaunch ? "相关项目正在启动，请在启动结束后重新核对。" : "环境库无法读取，已禁止移除。",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if removing && impact.requiresAcknowledgement {
                Toggle("我已了解部分关联无法核对，仍要移除这些登记", isOn: $acknowledged)
                    .accessibilityIdentifier("python.impact.acknowledge")
            }
            HStack(spacing: AppTokens.inlineGap) {
                Spacer()
                Button(removing ? "取消" : "完成", action: close).keyboardShortcut(.cancelAction)
                if removing {
                    Button("移除 \(impact.rows.count) 条登记", role: .destructive) {
                        guard review.canConfirm(acknowledged: acknowledged) else { return }
                        confirm(acknowledged)
                    }
                    .disabled(!review.canConfirm(acknowledged: acknowledged))
                    .accessibilityIdentifier("python.impact.remove")
                }
            }
        }
        .padding(AppTokens.compactMargin).frame(width: 540, height: 460)
    }

    private var scope: some View {
        VStack(alignment: .leading, spacing: 4) {
            if impact.projectsUnknown && impact.tasksUnknown {
                Label("任务库和项目库均无法读取，无法核对关联。", systemImage: "exclamationmark.triangle")
            } else if impact.requiresAcknowledgement {
                Label(review.projectSummary, systemImage: "exclamationmark.triangle")
            } else {
                Text(review.projectSummary).foregroundStyle(.secondary)
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func environment(_ row: PythonEnvironmentImpact.Row) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Text(verbatim: "\(row.position) · \(row.name)").font(.headline).accessibilityAddTraits(.isHeader)
            if row.directProjects.isEmpty && row.tasks.isEmpty {
                Text(impact.requiresAcknowledgement ? "可用数据中未查到关联，部分关联未知。" : "未关联项目或命令任务。")
                    .foregroundStyle(.secondary)
            }
            ForEach(row.directProjects) { link in project(link, direct: true) }
            ForEach(row.tasks) { task in
                VStack(alignment: .leading, spacing: 4) {
                    Label { Text(verbatim: "绑定任务 · \(task.name)").fontWeight(.medium) } icon: { Image(systemName: "terminal") }
                    if task.pathMismatch {
                        Label("任务保存的环境路径已不同，需重新选择环境。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    ForEach(task.projects) { link in project(link, direct: false).padding(.leading, AppTokens.compactMargin) }
                }
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func project(_ link: PythonEnvironmentImpact.Link, direct: Bool) -> some View {
        let role = direct ? "直接关联" : "经任务关联"
        let startup = link.startupNumber.map { " · 启动项 \($0)" } ?? ""
        return Label {
            Text(verbatim: "\(role) · \(link.name) · 资源 \(link.position)\(startup)")
        } icon: {
            Image(systemName: direct ? "folder" : "arrow.turn.down.right")
        }
    }
}
