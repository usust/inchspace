import SwiftUI

struct RunnerOutputComparisonView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    let request: RunnerOutputRequest
    @State private var current = 0
    @State private var review: (source: RunnerOutputRequest.Pair, diff: RemoteTextDifference)?

    private var source: RunnerOutputRequest.Pair? {
        guard !store.historyUnreadable else { return nil }
        let names = RunnerHistoryTaskNames(tasks: store.tasks, groups: store.taskGroups)
        return request.resolve(history: store.history, names: names)
    }

    var body: some View {
        let pair = source
        AppEditorSheet("对比输出", subtitle: "仅比较已保留的末尾片段，每次最多 \(RunnerHistory.lineLimit) 行、\(RunnerHistory.outputLimit / 1024) KiB。",
                       width: 760, tool: .runner) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                if let pair, let review, review.source == pair {
                    let diff = review.diff
                    TextDifferenceNavigation(diff: diff, current: $current, identicalText: "两次保留的输出片段相同")
                    HStack(spacing: 0) {
                        heading("A", pair.left)
                        heading("B", pair.right)
                    }
                    TextDifferenceRows(diff: diff, target: diff.hunks.indices.contains(current) ? diff.hunks[current] : nil)
                    TextDifferenceLegend(diff: diff)
                } else {
                    ProgressView("正在对比输出…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(height: 324).padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("关闭", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .onChange(of: pair) { _, _ in review = nil; dismiss() }
        .task {
            guard let pair else { dismiss(); return }
            do {
                let diff = try await pair.compare()
                guard !Task.isCancelled, source == pair else { return }
                review = (pair, diff)
            } catch {
                if !Task.isCancelled { dismiss() }
            }
        }
    }

    private func heading(_ side: String, _ fragment: RunnerOutputRequest.Fragment) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(side) · \(fragment.name)").font(.headline).lineLimit(1).truncationMode(.middle).help(fragment.name)
            Text("结束 \(fragment.finishedAt.formatted(date: .numeric, time: .standard)) · \(fragment.result.title)")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
        }.padding(.horizontal, AppTokens.inlineGap).frame(maxWidth: .infinity, alignment: .leading)
    }
}
