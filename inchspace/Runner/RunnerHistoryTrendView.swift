import Charts
import SwiftUI

struct RunnerHistoryTrendView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    let taskID: UUID
    let resultFilter: RunnerRun.Result?
    let locate: (RunnerTrendLocation) -> Bool
    @State private var recordsChanged = false

    var body: some View {
        let name = RunnerHistoryTaskNames(tasks: store.tasks, groups: store.taskGroups)[taskID]
        let trend = RunnerHistoryTrend(history: store.history, taskID: taskID)
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                Text("耗时趋势").font(AppTokens.sectionTitle).fixedSize()
                if let name {
                    Text(name).lineLimit(1).truncationMode(.middle).help(name)
                }
                Spacer(minLength: 0)
                Button("返回运行历史", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(AppTokens.cardPadding)
            Divider()
            if store.historyUnreadable {
                ContentUnavailableView("运行历史不可用", systemImage: "exclamationmark.triangle")
            } else if name == nil {
                ContentUnavailableView("任务已删除", systemImage: "clock.arrow.circlepath",
                                       description: Text("请返回运行历史并选择其他任务。"))
            } else if trend.samples.isEmpty {
                ContentUnavailableView("已没有保留的记录", systemImage: "clock.arrow.circlepath",
                                       description: Text("返回后会保留原筛选条件。"))
            } else {
                HStack(spacing: 0) {
                    statistics(trend)
                        .padding(AppTokens.cardPadding).frame(width: 292)
                    Divider()
                    records(trend)
                }
            }
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 420, idealHeight: 470)
        .onChange(of: trend.samples.map(\.id)) { old, new in
            if !Set(old).isSubset(of: Set(new)) { recordsChanged = true }
        }
    }

    private func statistics(_ trend: RunnerHistoryTrend) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Text("已完成耗时（秒）").font(.headline)
            if let median = trend.median {
                chart(trend)
                Text("横轴为记录序号，空位表示其他结果或耗时无效。")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                LabeledContent("中位数", value: duration(median))
                LabeledContent("最近两次变化", value: changeText(trend.latestChange))
                Text("统计采用 \(trend.validCompletedCount) 条耗时有效的已完成记录。任务配置可能已变更。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("暂无有效耗时", systemImage: "chart.bar",
                                       description: Text("需要至少一条耗时有效的已完成记录。"))
            }
        }.monospacedDigit().frame(maxHeight: .infinity, alignment: .top)
    }

    private func chart(_ trend: RunnerHistoryTrend) -> some View {
        let count = trend.samples.count
        let labels = count <= 5 ? Array(1...count) : [1, (count + 1) / 2, count]
        let maximum = trend.samples.compactMap { $0.result == .completed ? $0.duration : nil }.max() ?? 0
        return Chart {
            ForEach(trend.samples.enumerated(), id: \.element.id) { index, sample in
                if sample.result == .completed, let value = sample.duration {
                    BarMark(x: .value("序号", index + 1), y: .value("耗时（秒）", value),
                            width: .fixed(min(28, 140 / CGFloat(count))))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("第 \(index + 1) 条，已完成")
                        .accessibilityValue(duration(value))
                    if value == 0 {
                        PointMark(x: .value("序号", index + 1), y: .value("耗时（秒）", 0))
                            .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    }
                }
            }
        }
        .chartXScale(domain: 0.5...(Double(count) + 0.5), range: .plotDimension(startPadding: 8, endPadding: 8))
        .chartYScale(domain: 0...(maximum > 0 ? maximum : 1))
        .chartXAxis {
            AxisMarks(values: labels) {
                AxisGridLine()
                AxisValueLabel(anchor: .top)
            }
        }
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
        .accessibilityLabel("已完成耗时，按记录序号排列，单位为秒")
    }

    private func records(_ trend: RunnerHistoryTrend) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Text("已保留 \(trend.samples.count) 次 · 按完成时间从旧到新").font(.headline)
            Text(RunnerRun.Result.allCases.map { "\($0.title) \(trend.count($0))" }.joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            if let resultFilter, trend.count(resultFilter) < trend.samples.count {
                Text("含「\(resultFilter.title)」筛选隐藏的 \(trend.samples.count - trend.count(resultFilter)) 条记录。返回会保留筛选。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if recordsChanged {
                Label("部分记录已移除，请重新核对。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(trend.samples.enumerated(), id: \.element.id) { index, sample in
                        row(sample, position: index + 1)
                        if index + 1 < trend.samples.count { Divider() }
                    }
                }
            }
        }.padding(AppTokens.cardPadding)
    }

    private func row(_ sample: RunnerHistoryTrend.Sample, position: Int) -> some View {
        let location = RunnerTrendLocation(taskID: taskID, runID: sample.id, result: sample.result,
                                           originalFilter: resultFilter)
        let time = sample.finishedAt?.formatted(date: .numeric, time: .standard) ?? "完成时间无效"
        let elapsed = sample.duration.map(duration) ?? "耗时无效"
        let severity: AppSeverity = switch sample.result {
        case .completed: .success
        case .stopped: .neutral
        case .failed, .launchFailed: .error
        }
        return HStack(spacing: AppTokens.inlineGap) {
            Text("\(position)").foregroundStyle(.secondary).frame(width: 22, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Label { Text(sample.result.title) } icon: {
                    Image(systemName: severity.symbol).foregroundStyle(severity.color)
                }
                Text(time).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text(elapsed).font(.callout)
            Button(location.actionTitle) {
                if locate(location) { dismiss() }
                else { recordsChanged = true }
            }.fixedSize()
        }
        .monospacedDigit().frame(minHeight: AppTokens.minRowHeight)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("第 \(position) 条，\(time)，\(sample.result.title)，\(elapsed)，\(location.actionTitle)")
    }

    private func duration(_ value: TimeInterval) -> String {
        if value > 0, value < 0.001 { return "小于 0.001 秒" }
        return value.formatted(.number.precision(.fractionLength(0...3))) + " 秒"
    }

    private func changeText(_ difference: TimeInterval?) -> String {
        guard let difference else { return "不足两次" }
        if difference == 0 { return "相同" }
        return (difference > 0 ? "增加 " : "减少 ") + duration(abs(difference))
    }
}
