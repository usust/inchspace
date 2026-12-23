import Foundation

/// A projection of the retained history. Never keep run objects or their output in the report.
struct RunnerHistoryFailures {
    struct Entry: Identifiable, Equatable {
        let id: UUID
        let latestResult: RunnerRun.Result
        let latestFailureID: UUID
        let latestFailureResult: RunnerRun.Result
        let failedAt: Date?
        let failedCount: Int
        let launchFailedCount: Int
        let hasSuccessAfterFailure: Bool

        func location(filter: RunnerRun.Result?) -> RunnerTrendLocation {
            RunnerTrendLocation.allTasks(taskID: id, runID: latestFailureID,
                                         result: latestFailureResult, originalFilter: filter)
        }
    }

    let total: Int
    let rows: [Entry]

    init(history: RunnerHistory) {
        let records = history.records
        total = records.count
        // Insertion order is newest first, even when the system clock moves backwards.
        let groups = Dictionary(grouping: records.indices) { records[$0].taskID }
        var ordered: [(position: Int, entry: Entry)] = []
        for (taskID, indices) in groups {
            guard let latest = indices.first,
                  let position = indices.first(where: { records[$0].result.isFailure }) else { continue }
            let failure = records[position]
            let entry = Entry(
                id: taskID, latestResult: records[latest].result,
                latestFailureID: failure.id, latestFailureResult: failure.result,
                failedAt: failure.finishedAt.timeIntervalSinceReferenceDate.isFinite ? failure.finishedAt : nil,
                failedCount: indices.count { records[$0].result == .failed },
                launchFailedCount: indices.count { records[$0].result == .launchFailed },
                hasSuccessAfterFailure: indices.contains { $0 < position && records[$0].result == .completed }
            )
            ordered.append((position, entry))
        }
        ordered.sort { lhs, rhs in
            let left = lhs.entry.latestResult.isFailure, right = rhs.entry.latestResult.isFailure
            return left == right ? lhs.position < rhs.position : left
        }
        rows = ordered.map(\.entry)
    }
}
