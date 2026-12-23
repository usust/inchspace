import Foundation

nonisolated struct ArchiveBatchUndoRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    let batch: ArchiveBatchUndo
    let scope: ArchiveWorkspaceScope
    let revision: UUID
}

extension ArchiveService {
    /// Keep validation and all journal operations on this actor without yielding between steps.
    /// Each move still goes through the regular on-disk checks and durable undo journal.
    func undoReviewedBatch(_ request: ArchiveBatchUndoRequest) -> (completed: [ArchiveBatchUndo.Action], failure: String?) {
        ArchiveWorkspaceScope.$current.withValue(request.scope) {
            var completed: [ArchiveBatchUndo.Action] = []
            do {
                try Task.checkCancellation()
                guard request.batch.issue == nil, !request.batch.actions.isEmpty,
                      try workspaceScope(matching: request.scope) == request.scope,
                      ArchiveBatchUndo.batches(in: state).contains(request.batch) else {
                    throw ArchiveError("整理记录已变化，请重新核对这批操作。")
                }
                for action in request.batch.actions {
                    try Task.checkCancellation()
                    switch action {
                    case .file(let operation):
                        try undoAndSettle(operation)
                    case .directory(let operation):
                        try undoAIDirectory(planID: request.batch.id, operationID: operation.id)
                    }
                    completed.append(action)
                }
                return (completed, nil)
            } catch {
                return (completed, error.localizedDescription)
            }
        }
    }

    func undoAndSettle(_ operation: ArchiveOperation) throws {
        guard state.operations.first(where: { $0.id == operation.id }) == operation else {
            throw ArchiveError("文件操作记录已变化，请重新核对。")
        }
        try undo(operation.id)
        // A restored file stays settled at its original location, with its result attached.
        try markSettled([operation.source.path: operation.fingerprint], removing: [operation.destination.path])
        try moveRecords(from: operation.destination.path, to: operation.source.path)
    }
}

nonisolated extension ArchiveBatchUndo.Action {
    func affects(_ item: ArchiveFileActivity) -> Bool {
        let path = item.record?.path ?? item.path
        switch self {
        case .file(let operation):
            if let id = item.record?.operationID { return id == operation.id }
            return path == operation.destination.path || (item.status == .completed && item.path == operation.source.path)
        case .directory(let operation):
            return operation.action == .move && path.hasPrefix(operation.target.path + "/")
        }
    }
}
