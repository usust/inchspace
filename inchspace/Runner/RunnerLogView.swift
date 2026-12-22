import SwiftUI

struct RunnerLogResults {
    let entries: [RunnerLogEntry]
    let total: Int
    let filtered: Bool

    init(logs: [RunnerLogEntry], search: String) {
        total = logs.count
        filtered = !search.isEmpty
        entries = filtered ? logs.filter { $0.message.localizedCaseInsensitiveContains(search) } : logs
    }

    var countText: String { filtered ? "匹配 \(entries.count) 条，共 \(total) 条" : "共 \(total) 条" }
    var clearMessage: String {
        let hidden = total - entries.count
        let scope = hidden > 0 ? "，包括未匹配的 \(hidden) 条" : ""
        return "将清空当前会话的全部 \(total) 条日志\(scope)。不会停止任务或删除运行历史中单独保留的输出。"
    }
}

struct RunnerLogView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    let task: RunnerTask
    @State private var search = ""
    @State private var autoScroll = true
    @State private var scrolling = false
    @State private var readingHistory = false
    @State private var confirmsClear = false
    @State private var showingHistory = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let snapshot = store.snapshots[task.id] ?? RunnerTaskSnapshot(id: task.id)
        let results = RunnerLogResults(logs: snapshot.logs, search: search)
        let entries = results.entries
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                WorkspaceTaskIcon(task: task, size: 32)
                AppFeatureTitle(task.name, subtitle: "运行日志").help(task.name)
                Spacer(minLength: 0)
                LocalToolSearchField(prompt: "搜索日志", text: $search, findTitle: "搜索日志")
                    .frame(minWidth: 136, idealWidth: 188, maxWidth: 210)
                Toggle("自动滚动", isOn: $autoScroll).toggleStyle(.switch).controlSize(.small)
                    .help("向上查看历史时暂停，回到底部后继续跟随")
                Button("清空实时日志…") { confirmsClear = true }.disabled(results.total == 0)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(AppTokens.compactMargin)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if entries.isEmpty {
                            Text(search.isEmpty ? "任务运行后，日志会实时显示在这里。" : "没有匹配的日志。")
                                .foregroundStyle(.secondary).padding(24)
                        }
                        ForEach(entries) { entry in
                            HStack(alignment: .top, spacing: 16) {
                                Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                    .foregroundStyle(.secondary).frame(width: 82, alignment: .leading)
                                Text(entry.message)
                                    .foregroundStyle(entry.isError ? Color.red.opacity(0.9) : Color(nsColor: .textColor))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.callout.monospaced())
                            .padding(.horizontal, 20).padding(.vertical, 4)
                            .id(entry.id)
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.82))
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
                .defaultScrollAnchor(autoScroll && !readingHistory && !scrolling ? .bottom : .top, for: .sizeChanges)
                .onScrollPhaseChange { _, phase, context in
                    if phase == .idle && scrolling {
                        let value = context.geometry
                        readingHistory = value.contentSize.height - value.containerSize.height - value.contentOffset.y > 24
                    }
                    scrolling = phase == .tracking || phase == .interacting || phase == .decelerating
                }
                .onChange(of: entries.last?.id) { _, id in
                    guard let id else { readingHistory = false; return }
                    guard autoScroll, !readingHistory, !scrolling else { return }
                    proxy.scrollTo(id, anchor: .bottom)
                }
                .onChange(of: autoScroll) { _, follow in
                    guard follow, let last = entries.last else { return }
                    readingHistory = false
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
                .overlay(alignment: .bottom) {
                    if let last = entries.last, readingHistory || !autoScroll {
                        Button("回到最新", systemImage: "arrow.down") {
                            readingHistory = false
                            withAnimation(reduceMotion ? nil : AppMotion.feedback) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).padding(.bottom, AppTokens.rowGap)
                    }
                }
            }
            HStack {
                AppStatusBadge(snapshot.state.title, severity: snapshot.state.severity, symbol: snapshot.state.symbol)
                if let code = snapshot.lastExitCode { Text("最近退出代码 \(code)") }
                Button("运行历史", systemImage: "clock.arrow.circlepath") { showingHistory = true }.buttonStyle(.link)
                Spacer()
                if snapshot.omittedLogCount > 0 { Text("已省略 \(snapshot.omittedLogCount) 条更早的日志") }
                Text(results.countText).monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 34)
        }
        .frame(minWidth: 690, minHeight: 460)
        .sheet(isPresented: $showingHistory) { RunnerHistoryView(store: store, taskID: task.id) }
        .confirmationDialog("清空“\(task.name)”的全部实时日志？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空实时日志", role: .destructive) { store.clearLogs(task.id) }
            Button("取消", role: .cancel) {}
        } message: { Text(results.clearMessage) }
    }
}
