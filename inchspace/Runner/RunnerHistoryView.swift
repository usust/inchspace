import SwiftUI

struct RunnerHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    @State private var taskID: UUID?
    @State private var selection = RunnerHistorySelection()
    @State private var confirmingClear = false
    @State private var confirmingRetention = false

    init(store: RunnerStore, taskID: UUID? = nil) {
        self.store = store
        _taskID = State(initialValue: taskID)
    }

    private var task: RunnerTask? { store.tasks.first { $0.id == taskID } }
    private var runs: [RunnerRun] { taskID.map { store.history.runs($0) } ?? store.history.records }
    var body: some View {
        let chosen = selection.selected(in: runs)
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                Text("运行历史").font(.title3.weight(.semibold))
                Picker("任务", selection: $taskID) {
                    Text("全部任务").tag(UUID?.none)
                    ForEach(store.tasks) { task in Text(task.name).tag(Optional(task.id)) }
                }.labelsHidden().frame(maxWidth: 230)
                Spacer()
                if let task { retention(task.id).disabled(store.historyUnreadable) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(AppTokens.cardPadding)
            if let error = store.historyError { AppBanner(error, severity: .error).padding(.horizontal) }
            Divider()
            if runs.isEmpty {
                ContentUnavailableView("还没有运行历史", systemImage: "clock.arrow.circlepath",
                                       description: Text("任务结束后会记录时间和退出结果。默认不保存输出。"))
            } else {
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(runs) { item in runRow(item, selected: chosen.contains { $0.id == item.id }) }
                        }.padding(8)
                    }.frame(width: 248)
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        if chosen.count == 2 {
                            let change = chosen[0].duration - chosen[1].duration
                            Text(abs(change) < 0.0005 ? "两次运行耗时相同" : "最近结束的一次耗时" + (change > 0 ? "增加 " : "减少 ") + duration(abs(change)))
                                .font(.headline).monospacedDigit()
                        } else if chosen.isEmpty {
                            ContentUnavailableView("请选择运行记录", systemImage: "checkmark.circle", description: Text("选择一条查看详情，选择两条对比结果和耗时。"))
                        } else { Text("再选一次运行可对比结果和耗时").foregroundStyle(.secondary) }
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(chosen) { item in detail(item) }
                        }.frame(maxHeight: .infinity, alignment: .top)
                    }.padding(AppTokens.cardPadding).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            HStack {
                Text("每项任务保留最近 \(RunnerHistory.taskLimit) 次，共计最多 \(RunnerHistory.totalLimit) 次。选择单个任务可设置输出保留方式。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(taskID == nil ? "清空全部历史…" : "清空此任务历史…", role: .destructive) { confirmingClear = true }
                    .disabled(runs.isEmpty && !(taskID == nil && store.historyUnreadable))
            }.padding(AppTokens.cardPadding)
        }
        .frame(minWidth: 760, idealWidth: 820, minHeight: 420, idealHeight: 470)
        .onChange(of: taskID) { _, _ in selection = RunnerHistorySelection() }
        .confirmationDialog(task.map { "清空“\($0.name)”的历史？" } ?? "清空全部任务的运行历史？",
                            isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) {
                if store.clearHistory(taskID) { selection = RunnerHistorySelection() }
            }
        } message: { Text("会移除历史记录和保留的输出，不影响实时日志和运行中的任务。") }
    }

    private func retention(_ id: UUID) -> some View {
        let keep = store.history.retaining.contains(id)
        return Toggle("保留输出", isOn: Binding(get: { keep }, set: { _ in confirmingRetention = true }))
            .toggleStyle(.switch).controlSize(.small)
            .confirmationDialog(keep ? "关闭并删除已保留的输出？" : "在本机保留此任务的部分输出？",
                                isPresented: $confirmingRetention, titleVisibility: .visible) {
                if keep { Button("关闭并删除", role: .destructive) { store.retainOutput(false, for: id) } }
                else { Button("从下次运行起保留") { store.retainOutput(true, for: id) } }
            } message: {
                Text(keep ? "保留本任务的运行时间和结果，删除历史输出。" : "输出可能包含敏感信息。仅保存每次运行最后 100 行，最多 16 KiB，以本机用户可读写的文件存储。")
            }
    }

    private func runRow(_ item: RunnerRun, selected: Bool) -> some View {
        return Button {
            selection.toggle(item.id, in: runs)
        } label: {
            HStack {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name(item)).fontWeight(.medium).lineLimit(1)
                    Text(timestamp(item.startedAt)).font(.caption).foregroundStyle(.secondary)
                    Text("\(item.result.title) · \(duration(item.duration))").font(.callout)
                }
                Spacer(minLength: 0)
            }.padding(8).contentShape(Rectangle())
                .background(Color.accentColor.opacity(selected ? 0.12 : 0), in: .rect(cornerRadius: 8))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func detail(_ item: RunnerRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name(item)).font(.headline).lineLimit(1)
            Text("开始  \(timestamp(item.startedAt))")
            Text("结束  \(timestamp(item.finishedAt))")
            Text("耗时  \(duration(item.duration))")
            Text("\(item.result.title) · 退出码 \(item.exitCode.map(String.init) ?? "—")")
            if let hint = item.hint { Text(hint).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Divider()
            if let output = item.output {
                ScrollView {
                    Text(output).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Text("未保留输出").foregroundStyle(.secondary) }
        }
        .font(.callout).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
    }

    private func name(_ item: RunnerRun) -> String { store.tasks.first { $0.id == item.taskID }?.name ?? "已删除任务" }
    private func timestamp(_ date: Date) -> String { date.formatted(date: .numeric, time: .standard) }
    private func duration(_ seconds: TimeInterval) -> String {
        seconds.formatted(.number.precision(.fractionLength(0...3))) + " 秒"
    }
}
