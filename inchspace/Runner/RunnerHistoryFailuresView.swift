import SwiftUI

/// A read-only summary of failure metadata retained in runner history.
/// The view deliberately receives a projection instead of a store, so it can
/// never display commands or captured output and cannot start or clear a task.
struct RunnerHistoryFailuresView: View {
    @Environment(\.dismiss) private var dismiss

    let report: RunnerHistoryFailures?
    let names: RunnerHistoryTaskNames
    let resultFilter: RunnerRun.Result?
    let locate: (RunnerTrendLocation) -> Bool

    @State private var locationFailed = false

    var body: some View {
        AppEditorSheet("按任务排查失败", subtitle: "按记录写入顺序判断最近一次失败，最近一次运行仍失败的任务排在前面", width: 760,
                       tool: .runner) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                if locationFailed {
                    AppBanner("最近失败记录已变化，未定位。已保留原筛选和当前选择。", severity: .warning,
                              actionTitle: "知道了") { locationFailed = false }
                }
                if let report {
                    header(report)
                    content(report)
                } else {
                    unreadable
                }
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
            .frame(height: 324, alignment: .top)
        } footer: {
            Button("返回运行历史", systemImage: "chevron.backward", action: dismiss.callAsFunction)
                .keyboardShortcut(.cancelAction)
        }
        .interactiveDismissDisabled()
    }

    private func header(_ report: RunnerHistoryFailures) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(report.rows.count) 个任务有失败记录").font(.headline)
                Spacer()
                Text("已保留 \(report.total) 条 · 每个任务最近 \(RunnerHistory.taskLimit) 条，共最多 \(RunnerHistory.totalLimit) 条")
                    .font(.callout).foregroundStyle(.secondary)
            }.monospacedDigit()
            if let resultFilter {
                Text("这里包含「\(resultFilter.title)」筛选隐藏的记录。直接返回会保留原筛选和选择。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func content(_ report: RunnerHistoryFailures) -> some View {
        if report.total == 0 {
            ContentUnavailableView("还没有运行历史", systemImage: "clock.arrow.circlepath",
                                   description: Text("任务结束后会保留结果。此页只列运行失败和启动失败任务。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if report.rows.isEmpty {
            ContentUnavailableView("没有失败记录", systemImage: "checkmark.circle",
                                   description: Text("已保留的 \(report.total) 条记录中没有运行失败或启动失败。停止不计为失败。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    ForEach(report.rows) { entry in row(entry) }
                }
                .padding(.vertical, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("失败任务列表，共 \(report.rows.count) 项")
        }
    }

    private var unreadable: some View {
        ContentUnavailableView("运行历史不可用", systemImage: "exclamationmark.triangle",
                               description: Text("无法读取原历史文件。返回后可选择“重置全部历史”，此页不会显示不完整的失败统计。"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ entry: RunnerHistoryFailures.Entry) -> some View {
        let name = names[entry.id]
        let location = entry.location(filter: resultFilter)
        let label = name ?? "已删除任务 · \(entry.id.uuidString.suffix(8))"
        return HStack(spacing: AppTokens.cardPadding) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: label).font(.headline).lineLimit(1).truncationMode(.middle).help(label)
                Text("最近失败 · \(entry.latestFailureResult.title) · \(entry.failedAt.map(timestamp) ?? "时间无效")")
                    .font(.callout).monospacedDigit()
                Text("运行失败 \(entry.failedCount) 次 · 启动失败 \(entry.launchFailedCount) 次")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 5) {
                AppStatusBadge("最近结果 · \(entry.latestResult.title)", severity: statusSeverity(entry.latestResult))
                Text(recoveryText(entry)).font(.caption).foregroundStyle(.secondary)
            }.fixedSize()
            Button(location.actionTitle) {
                if name != nil, locate(location) { dismiss() }
                else { locationFailed = true }
            }
            .fixedSize().disabled(name == nil)
            .help(location.expandsFilter ? "显示全部运行结果，再定位最近失败记录" : "在运行历史中定位最近失败记录")
            .accessibilityHint(Text(verbatim: "查看“\(label)”的最近失败记录"))
        }
        .padding(AppTokens.rowGap)
        .appSurface()
        .accessibilityElement(children: .contain)
    }

    private func statusSeverity(_ result: RunnerRun.Result) -> AppSeverity {
        switch result {
        case .completed: .success
        case .stopped: .neutral
        case .failed, .launchFailed: .error
        }
    }

    private func recoveryText(_ entry: RunnerHistoryFailures.Entry) -> String {
        if entry.hasSuccessAfterFailure { return "失败后已有成功完成记录" }
        return "失败后尚无成功完成记录"
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(date: .numeric, time: .standard)
    }
}
