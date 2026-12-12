import SwiftUI

struct RunnerLogView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    let task: RunnerTask
    @State private var search = ""
    @State private var autoScroll = true
    @State private var confirmsClear = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var entries: [RunnerLogEntry] {
        let logs = store.snapshots[task.id]?.logs ?? []
        guard !search.isEmpty else { return logs }
        return logs.filter { $0.message.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                WorkspaceTaskIcon(task: task, size: 32)
                AppFeatureTitle(task.name, subtitle: "运行日志").help(task.name)
                Spacer(minLength: 0)
                LocalToolSearchField(prompt: "搜索日志", text: $search, findTitle: "搜索日志")
                    .frame(width: 210)
                Toggle("自动滚动", isOn: $autoScroll).toggleStyle(.switch).controlSize(.small)
                Button("清空…") { confirmsClear = true }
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
                .onChange(of: entries.count) { _, _ in
                    guard autoScroll, let last = entries.last else { return }
                    withAnimation(reduceMotion ? nil : AppMotion.feedback) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            HStack {
                let snapshot = store.snapshots[task.id] ?? RunnerTaskSnapshot(id: task.id)
                AppStatusBadge(snapshot.state.title, severity: snapshot.state.severity, symbol: snapshot.state.symbol)
                if let code = snapshot.lastExitCode { Text("最近退出代码 \(code)") }
                Spacer()
                Text("\(entries.count) 条")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 34)
        }
        .frame(minWidth: 690, minHeight: 460)
        .confirmationDialog("清空“\(task.name)”的日志？", isPresented: $confirmsClear) {
            Button("清空日志", role: .destructive) { store.clearLogs(task.id) }
        } message: { Text("当前显示的任务日志将被清除，任务会继续运行。") }
    }
}
