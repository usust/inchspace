import Foundation

/// A single task's retained metadata. No command or captured output belongs to a sample.
struct RunnerHistoryTrend {
    struct Sample: Identifiable, Equatable {
        let id: UUID
        let finishedAt: Date?
        let result: RunnerRun.Result
        let duration: TimeInterval?

        init(_ run: RunnerRun) {
            id = run.id
            finishedAt = run.finishedAt.timeIntervalSinceReferenceDate.isFinite ? run.finishedAt : nil
            result = run.result
            let seconds = run.finishedAt.timeIntervalSince(run.startedAt)
            duration = seconds.isFinite && seconds >= 0 ? seconds : nil
        }
    }

    let samples: [Sample]
    let validCompletedCount: Int
    let median: TimeInterval?
    let latestChange: TimeInterval?

    init(history: RunnerHistory, taskID: UUID) {
        // Reverse insertion order first. Stable sorting then preserves completion order for ties.
        samples = history.records.reversed().compactMap { run in
            run.taskID == taskID ? Sample(run) : nil
        }.sorted { left, right in
            (left.finishedAt?.timeIntervalSinceReferenceDate ?? .infinity) <
                (right.finishedAt?.timeIntervalSinceReferenceDate ?? .infinity)
        }
        let durations = samples.compactMap { $0.result == .completed ? $0.duration : nil }
        validCompletedCount = durations.count
        latestChange = durations.count >= 2 ? durations[durations.count - 1] - durations[durations.count - 2] : nil
        let sorted = durations.sorted()
        let middle = sorted.count / 2
        if sorted.isEmpty { median = nil }
        else if sorted.count.isMultiple(of: 2) {
            let lower = sorted[middle - 1]
            median = lower + (sorted[middle] - lower) / 2
        } else { median = sorted[middle] }
    }

    func count(_ result: RunnerRun.Result) -> Int {
        samples.count { $0.result == result }
    }
}

/// Keep only the identity and the filter change the user agreed to while the history list rebuilds.
struct RunnerTrendLocation: Equatable {
    enum Scope: Equatable {
        case task
        case allTasksLatestFailure
    }

    let taskID: UUID
    let runID: UUID
    let result: RunnerRun.Result
    let originalFilter: RunnerRun.Result?
    let scope: Scope

    init(taskID: UUID, runID: UUID, result: RunnerRun.Result,
         originalFilter: RunnerRun.Result?, scope: Scope = .task) {
        self.taskID = taskID
        self.runID = runID
        self.result = result
        self.originalFilter = originalFilter
        self.scope = scope
    }

    /// Creates a location originating from the all-tasks failure list. The
    /// run ID is the captured latest failure, so a delayed callback cannot
    /// locate an older row after a newer failure has been recorded.
    static func allTasks(taskID: UUID, runID: UUID, result: RunnerRun.Result,
                         originalFilter: RunnerRun.Result?) -> Self {
        Self(taskID: taskID, runID: runID, result: result,
             originalFilter: originalFilter,
             scope: .allTasksLatestFailure)
    }

    var expandsFilter: Bool { originalFilter != nil && originalFilter != result }
    var destinationFilter: RunnerRun.Result? { expandsFilter ? nil : originalFilter }
    var actionTitle: String { expandsFilter ? "显示全部结果并定位" : "定位" }

    func isCurrent(store: RunnerStore, selectedTask: UUID?, filter: RunnerRun.Result?) -> Bool {
        guard filter == originalFilter, !store.historyUnreadable,
              store.tasks.contains(where: { $0.id == taskID }),
              store.history.records.contains(where: { $0.taskID == taskID && $0.id == runID && $0.result == result }) else {
            return false
        }
        switch scope {
        case .task:
            return selectedTask == taskID
        case .allTasksLatestFailure:
            guard selectedTask == nil, result.isFailure else { return false }
            // RunnerHistory.records is newest-first. Completion timestamps are
            // intentionally ignored because clocks can move backwards.
            let currentLatestFailure = store.history.records.first {
                $0.taskID == taskID && $0.result.isFailure
            }?.id
            return currentLatestFailure == runID
        }
    }

    func select(in store: RunnerStore, selectedTask: UUID?, filter: inout RunnerRun.Result?,
                selection: inout RunnerHistorySelection) -> Bool {
        guard isCurrent(store: store, selectedTask: selectedTask, filter: filter) else { return false }
        let runs = RunnerHistoryResults(history: store.history, taskID: selectedTask, result: destinationFilter).runs
        guard selection.select(runID, in: runs) else { return false }
        filter = destinationFilter
        return true
    }
}
