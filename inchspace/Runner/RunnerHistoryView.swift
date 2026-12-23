import SwiftUI

struct RunnerHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    @State private var taskID: UUID?
    @State private var resultFilter: RunnerRun.Result?
    @State private var selection = RunnerHistorySelection()
    @State private var outputRequest: RunnerOutputRequest?
    @State private var pendingClear: RunnerHistoryClearRequest?
    @State private var clearScopeChanged = false
    @State private var confirmingRetention = false
    @State private var historySheet: HistorySheet?
    @State private var pendingLocation: RunnerTrendLocation?
    @State private var locationFailed = false

    // Each presentation gets its own identity, even when reopening the same report.
    private struct HistorySheet: Identifiable {
        let id = UUID()
        let taskID: UUID?
    }

    init(store: RunnerStore, taskID: UUID? = nil) {
        self.store = store
        _taskID = State(initialValue: taskID)
    }

    var body: some View {
        // Build the destination list before committing a filter change. A stale location leaves the prior filter intact.
        let visibleFilter = pendingLocation?.expandsFilter == true ? nil : resultFilter
        let results = RunnerHistoryResults(history: store.history, taskID: taskID, result: visibleFilter)
        let names = RunnerHistoryTaskNames(tasks: store.tasks, groups: store.taskGroups)
        let taskMissing = taskID.map { names[$0] == nil } ?? false
        VStack(spacing: 0) {
            header(results, names: names)
            if !store.historyUnreadable, let error = store.historyError { AppBanner(error, severity: .error).padding(.horizontal) }
            if clearScopeChanged {
                AppBanner("任务或运行记录已有变化，未清空历史。请核对范围后重新确认。", severity: .warning, actionTitle: "知道了") {
                    clearScopeChanged = false
                }.padding(.horizontal)
            }
            if locationFailed {
                AppBanner("记录或任务已有变化，未定位。已保留原筛选。", severity: .warning, actionTitle: "知道了") {
                    locationFailed = false
                }.padding(.horizontal)
            }
            Divider()
            ScrollViewReader { proxy in
                content(results, names: names, taskMissing: taskMissing, visibleFilter: visibleFilter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: pendingLocation) {
                        guard let location = pendingLocation else { return }
                        await Task.yield()
                        guard !Task.isCancelled, pendingLocation == location else { return }
                        finishLocation(location, proxy: proxy)
                    }
            }
            Divider()
            footer(results, taskMissing: taskMissing)
        }
        .disabled(pendingLocation != nil)
        .frame(minWidth: 760, idealWidth: 820, minHeight: 420, idealHeight: 470)
        .onChange(of: taskID) { _, _ in resetScope() }
        .onChange(of: results.runs.map(\.id)) { _, _ in
            guard pendingLocation == nil else { return }
            selection.reconcile(in: results.runs)
            if outputRequest != RunnerOutputRequest(selection: selection, visible: results.runs) { outputRequest = nil }
        }
        .sheet(item: $historySheet) { sheet in
            let locate: (RunnerTrendLocation) -> Bool = { requestLocation($0, from: sheet) }
            if let taskID = sheet.taskID {
                RunnerHistoryTrendView(store: store, taskID: taskID, resultFilter: resultFilter, locate: locate)
            } else {
                RunnerHistoryFailuresView(report: store.historyUnreadable ? nil : RunnerHistoryFailures(history: store.history),
                                          names: names, resultFilter: resultFilter, locate: locate)
            }
        }
        .sheet(item: $outputRequest) { request in
            RunnerOutputComparisonView(store: store, request: request)
        }
        .confirmationDialog(pendingClear?.title ?? "清空历史？", isPresented: Binding(
            get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }
        ), titleVisibility: .visible, presenting: pendingClear) { request in
            Button(request.historyUnreadable ? "重置全部历史" : "清空历史", role: .destructive) {
                guard request.isCurrent(store: store, taskID: taskID, result: resultFilter) else {
                    clearScopeChanged = true
                    return
                }
                if store.clearHistory(request.taskID) { resetScope() }
            }
            Button("取消", role: .cancel) {}
        } message: { request in Text(request.message) }
    }

    @ViewBuilder
    private func content(_ results: RunnerHistoryResults, names: RunnerHistoryTaskNames, taskMissing: Bool,
                         visibleFilter: RunnerRun.Result?) -> some View {
        if store.historyUnreadable {
            ContentUnavailableView("运行历史不可用", systemImage: "exclamationmark.triangle",
                                   description: Text(store.historyError ?? "原文件已保留。选择「全部任务」后可重置历史记录。"))
        } else if taskMissing {
            ContentUnavailableView("任务已删除", systemImage: "clock.arrow.circlepath",
                                   description: Text("请选择其他任务查看历史。"))
        } else if pendingLocation != nil && results.runs.isEmpty {
            ContentUnavailableView("正在核对记录", systemImage: "arrow.triangle.2.circlepath",
                                   description: Text("定位请求正在重新检查任务和运行记录。"))
        } else if results.total == 0 {
            ContentUnavailableView("还没有运行历史", systemImage: "clock.arrow.circlepath",
                                   description: Text("任务结束后会记录时间和退出结果。默认不保存输出。"))
        } else if results.runs.isEmpty {
            ContentUnavailableView {
                Label("没有符合条件的运行记录", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("当前范围内没有「\(resultFilter?.title ?? "")」记录。")
            } actions: {
                Button("显示全部结果") { changeFilter(nil) }
            }
        } else {
            history(results.runs, names: names)
                .id(taskID).id(visibleFilter)
        }
    }

    private func finishLocation(_ location: RunnerTrendLocation, proxy: ScrollViewProxy) {
        defer { pendingLocation = nil }
        guard location.select(in: store, selectedTask: taskID, filter: &resultFilter, selection: &selection) else {
            locationFailed = true
            let current = RunnerHistoryResults(history: store.history, taskID: taskID, result: resultFilter)
            selection.reconcile(in: current.runs)
            return
        }
        locationFailed = false
        proxy.scrollTo(location.runID, anchor: .center)
    }

    private func requestLocation(_ location: RunnerTrendLocation, from sheet: HistorySheet) -> Bool {
        guard historySheet?.id == sheet.id, sheet.taskID == taskID, pendingLocation == nil,
              location.isCurrent(store: store, selectedTask: taskID, filter: resultFilter) else { return false }
        pendingLocation = location
        return true
    }

    private func changeFilter(_ filter: RunnerRun.Result?) {
        guard pendingLocation == nil, resultFilter != filter else { return }
        resetScope()
        resultFilter = filter
    }

    private func resetScope() {
        pendingLocation = nil
        locationFailed = false
        historySheet = nil
        pendingClear = nil
        outputRequest = nil
        selection = RunnerHistorySelection()
        clearScopeChanged = false
    }

    private func header(_ results: RunnerHistoryResults, names: RunnerHistoryTaskNames) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            VStack(alignment: .leading, spacing: 2) {
                Text("运行历史").font(AppTokens.sectionTitle)
                if !store.historyUnreadable {
                    Text(results.countText).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }.fixedSize()
            Picker("任务", selection: $taskID) {
                Text("全部任务").tag(UUID?.none)
                if let taskID, names[taskID] == nil { Text("已删除任务").tag(Optional(taskID)) }
                ForEach(store.tasks) { task in Text(names[task.id] ?? task.name).tag(Optional(task.id)) }
            }
            .labelsHidden().frame(maxWidth: 230).lineLimit(1).truncationMode(.middle)
            .help(taskID.map { names[$0] ?? "已删除任务" } ?? "全部任务")
            Picker("运行结果", selection: Binding(get: { resultFilter }, set: changeFilter)) {
                Text("全部结果").tag(RunnerRun.Result?.none)
                ForEach(RunnerRun.Result.allCases, id: \.self) { result in
                    Text(result.title).tag(Optional(result))
                }
            }.labelsHidden().fixedSize().disabled(store.historyUnreadable).help("按运行结果筛选")
            Spacer(minLength: 0)
            if let taskID, let name = names[taskID] {
                Button("耗时趋势…") { historySheet = HistorySheet(taskID: taskID) }
                    .fixedSize().disabled(store.historyUnreadable || results.total == 0)
                    .help("查看“\(name)”全部已保留记录的耗时和结果")
                retention(taskID, name: name).disabled(store.historyUnreadable)
            } else if taskID == nil, !store.historyUnreadable {
                Button("按任务排查失败…") { historySheet = HistorySheet(taskID: nil) }
                    .fixedSize()
                    .help("按任务汇总最近失败记录，忽略当前结果筛选")
            }
            Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(AppTokens.cardPadding)
    }

    private func footer(_ results: RunnerHistoryResults, taskMissing: Bool) -> some View {
        let title = store.historyUnreadable ? "重置全部历史…" : taskID == nil ? "清空全部历史…" : "清空此任务全部历史…"
        return HStack {
            if store.historyUnreadable {
                Text("重置将覆盖所有任务的历史和输出保留设置。")
            } else if results.hidden > 0 {
                Text("清空会同时删除筛选隐藏的 \(results.hidden) 条记录和已保留的输出。")
            } else {
                Text("每项任务保留最近 \(RunnerHistory.taskLimit) 次，共计最多 \(RunnerHistory.totalLimit) 次。选择单个任务可设置输出保留方式。")
            }
            Spacer()
            Button(title) {
                clearScopeChanged = false
                pendingClear = RunnerHistoryClearRequest(store: store, taskID: taskID, result: resultFilter)
            }
            .font(.body).fixedSize()
            .disabled(store.historyUnreadable ? taskID != nil : taskMissing || results.total == 0)
        }.font(.callout).foregroundStyle(.secondary).padding(AppTokens.cardPadding)
    }

    private func history(_ runs: [RunnerRun], names: RunnerHistoryTaskNames) -> some View {
        // A temporarily expanded list must never display an unrelated run's retained output.
        let chosen = pendingLocation == nil ? selection.chronological(in: runs) : []
        return HStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(runs) { item in
                        runRow(item, name: names[item.taskID] ?? "已删除任务", selected: chosen.contains { $0.id == item.id }) {
                            guard pendingLocation == nil else { return }
                            selection.toggle(item.id, in: runs)
                        }.id(item.id)
                    }
                }.padding(AppTokens.inlineGap)
            }.frame(width: 248)
            Divider()
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                if pendingLocation != nil {
                    ProgressView("正在定位…")
                } else if let request = RunnerOutputRequest(selection: selection, visible: runs) {
                    let change = chosen[1].duration - chosen[0].duration
                    let summary = Text(abs(change) < 0.0005 ? "两次运行耗时相同" : "右侧比左侧耗时" + (change > 0 ? "增加 " : "减少 ") + duration(abs(change)))
                        .font(.headline).monospacedDigit().fixedSize()
                    let compare = Button("对比输出…") { outputRequest = request }
                        .fixedSize().disabled(request.resolve(history: store.history, names: names) == nil)
                        .help("两次运行都需有已保留的输出。仅对比保留的片段。")
                    ViewThatFits(in: .horizontal) {
                        HStack { summary; Spacer(); compare }
                        VStack(alignment: .leading) { summary; compare }
                    }
                } else if chosen.isEmpty {
                    ContentUnavailableView("请选择运行记录", systemImage: "checkmark.circle", description: Text("选择一条查看详情，选择两条对比结果和耗时。"))
                } else { Text("再选一次运行可对比结果和耗时").foregroundStyle(.secondary) }
                HStack(alignment: .top, spacing: AppTokens.rowGap) {
                    ForEach(chosen) { item in detail(item, name: names[item.taskID] ?? "已删除任务") }
                }.frame(maxHeight: .infinity, alignment: .top)
            }.padding(AppTokens.cardPadding).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func retention(_ id: UUID, name: String) -> some View {
        let keep = store.history.retaining.contains(id)
        return Toggle("保留输出", isOn: Binding(get: { keep }, set: { _ in confirmingRetention = true }))
            .toggleStyle(.switch).controlSize(.small).fixedSize()
            .help("设置“\(name)”的输出保留方式，适用于所有运行结果")
            .confirmationDialog(keep ? "关闭“\(name)”的输出保留？" : "在本机保留“\(name)”的部分输出？",
                                isPresented: $confirmingRetention, titleVisibility: .visible) {
                if keep { Button("关闭并删除", role: .destructive) { store.retainOutput(false, for: id) } }
                else { Button("从下次运行起保留") { store.retainOutput(true, for: id) } }
            } message: {
                Text(keep ? "将删除此任务全部历史输出，包括筛选隐藏的输出。正在运行的任务本次也不再保留输出。运行时间和结果会保留。" : "输出可能包含敏感信息。每次运行仅保存最后 100 行，最多 16 KiB，以本机用户可读写的文件存储。")
            }
    }

    private func runRow(_ item: RunnerRun, name: String, selected: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(timestamp(item.startedAt)).font(.caption).foregroundStyle(.secondary)
                    Text("\(item.result.title) · \(duration(item.duration))").font(.callout)
                }
                Spacer(minLength: 0)
            }.padding(8).contentShape(Rectangle())
                .background(Color.accentColor.opacity(selected ? 0.12 : 0), in: .rect(cornerRadius: 8))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).help(name)
    }

    private func detail(_ item: RunnerRun, name: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name).font(.headline).lineLimit(1).truncationMode(.middle).help(name)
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

    private func timestamp(_ date: Date) -> String { date.formatted(date: .numeric, time: .standard) }
    private func duration(_ seconds: TimeInterval) -> String {
        seconds.formatted(.number.precision(.fractionLength(0...3))) + " 秒"
    }
}
