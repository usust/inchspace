import Foundation

/// A read-only, confirmation-safe view of one automatic-archive batch.
///
/// The plan stored in the AI journal is not sufficient on its own. File operations can
/// be undone one at a time, so this model joins each planned file with the current
/// operation journal before exposing an action. Directory operations live in the plan
/// journal and are checked against the current workspace configuration here.
nonisolated struct ArchiveBatchUndo: Equatable, Identifiable, Sendable {
    enum Action: Equatable, Sendable {
        case file(ArchiveOperation)
        case directory(ArchiveDirectoryOperation)
    }

    let id: UUID
    let createdAt: Date
    let actions: [Action]
    let alreadyUndone: Int
    let skipped: Int
    let issue: String?

    /// Returns the batches that still have something useful to show in the history.
    ///
    /// This function deliberately performs no filesystem access. The executor performs
    /// the final identity, collision and permission checks immediately before each
    /// mutation. The proposal is therefore safe to compare with a newly built value
    /// after the confirmation sheet has been shown.
    static func batches(in state: ArchiveState) -> [Self] {
        let plans = (state.ai?.plans ?? []).sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString > rhs.id.uuidString
        }
        let planCounts = plans.reduce(into: [UUID: Int]()) { $0[$1.id, default: 0] += 1 }
        var seenPlanIDs = Set<UUID>()

        var operations: [UUID: ArchiveOperation] = [:]
        var duplicateOperationIDs = Set<UUID>()
        operations.reserveCapacity(state.operations.count)
        for operation in state.operations {
            if operations.updateValue(operation, forKey: operation.id) != nil {
                duplicateOperationIDs.insert(operation.id)
            }
        }

        let workspace = uniqueWorkspace(in: state.configuration)
        return plans.compactMap { plan in
            guard !plan.files.isEmpty || !plan.directories.isEmpty else { return nil }
            if let workspace, !isRelated(plan, to: workspace) { return nil }
            guard seenPlanIDs.insert(plan.id).inserted else { return nil }
            if planCounts[plan.id, default: 0] > 1 {
                return blocked(plan, issue: Issue.duplicatePlan)
            }
            guard let workspace else { return blocked(plan, issue: Issue.invalidWorkspace) }
            return build(plan, state: state, workspace: workspace, operations: operations,
                         duplicateOperationIDs: duplicateOperationIDs)
        }
    }

    // MARK: - Building one batch

    private static func blocked(_ plan: ArchiveAIPlan, issue: String) -> Self {
        Self(id: plan.id, createdAt: plan.createdAt, actions: [], alreadyUndone: 0, skipped: 0, issue: issue)
    }

    private static func build(
        _ plan: ArchiveAIPlan,
        state: ArchiveState,
        workspace: ArchiveFolder,
        operations: [UUID: ArchiveOperation],
        duplicateOperationIDs: Set<UUID>
    ) -> Self? {
        var alreadyUndone = 0
        var skipped = 0
        var actions: [Action] = []
        var seen = Set<UUID>()

        for planned in plan.files.reversed() {
            guard seen.insert(planned.id).inserted, !duplicateOperationIDs.contains(planned.id) else {
                return blocked(plan, issue: Issue.duplicateRecord)
            }
            guard let current = operations[planned.id] else { return blocked(plan, issue: Issue.missingRecord) }
            guard sameStableOperation(planned, current) else {
                return blocked(plan, issue: Issue.changedRecord)
            }
            guard hasSafePaths(current, in: workspace.url) else {
                return blocked(plan, issue: Issue.unsafePath)
            }

            switch current.status {
            case .complete:
                guard !current.undoRequested else { return blocked(plan, issue: Issue.incompleteRecord) }
                let configuration = state.configuration
                guard !configuration.excludesFile(current.source, size: current.fingerprint.size),
                      !configuration.excludesFile(current.destination, size: current.fingerprint.size) else {
                    return blocked(plan, issue: Issue.excludedPath)
                }
                actions.append(.file(current))
            case .undone:
                alreadyUndone += 1
            case .needsReview, .notExecuted:
                skipped += 1
            case .planned, .undoPlanned:
                return blocked(plan, issue: Issue.incompleteRecord)
            }
        }

        // Keep the plan's order. The executor undoes files first, then directories
        // in the reverse order in which the plan applied them.
        for planned in plan.directories.reversed() {
            guard seen.insert(planned.id).inserted else { return blocked(plan, issue: Issue.duplicateRecord) }
            guard hasSafePaths(planned, in: workspace) else { return blocked(plan, issue: Issue.unsafePath) }

            switch planned.status {
            case .complete:
                if let failure = validate(planned, workspace: workspace, configuration: state.configuration) {
                    return blocked(plan, issue: failure)
                }
                actions.append(.directory(planned))
            case .undone:
                alreadyUndone += 1
            case .needsReview, .notExecuted:
                skipped += 1
            case .planned, .undoPlanned:
                return blocked(plan, issue: Issue.incompleteRecord)
            }
        }

        // A batch containing only already-undone or skipped records has no action to
        // confirm and is intentionally absent from the history.
        guard !actions.isEmpty else { return nil }
        return Self(id: plan.id, createdAt: plan.createdAt, actions: actions,
                    alreadyUndone: alreadyUndone, skipped: skipped, issue: nil)
    }

    // MARK: - Scope and record validation

    // Hide old workspaces as a whole. Once a plan touches this workspace, every
    // record must belong to it, even if a single step has already been undone.
    private static func isRelated(_ plan: ArchiveAIPlan, to workspace: ArchiveFolder) -> Bool {
        let root = workspace.url.path
        let prefix = root + "/"
        func touches(_ url: URL) -> Bool {
            let path = url.path
            return path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: prefix.utf8)
        }
        return plan.files.contains { touches($0.source) || touches($0.destination) } ||
            plan.directories.contains {
                $0.rootID == workspace.id.uuidString || touches($0.target) || $0.source.map(touches) == true
            }
    }

    private static func hasSafePaths(_ operation: ArchiveOperation, in root: URL) -> Bool {
        guard operation.sourceRole != .excluded,
              isWithin(operation.source, root), isWithin(operation.destination, root),
              isWithin(operation.staging, root), isWithin(operation.undoStaging, root),
              operation.source.path != operation.destination.path else { return false }
        return operation.staging.deletingLastPathComponent().path.utf8.elementsEqual(
            operation.source.deletingLastPathComponent().path.utf8) &&
            operation.undoStaging.deletingLastPathComponent().path.utf8.elementsEqual(
                operation.destination.deletingLastPathComponent().path.utf8)
    }

    private static func hasSafePaths(_ operation: ArchiveDirectoryOperation, in workspace: ArchiveFolder) -> Bool {
        guard operation.rootID == workspace.id.uuidString, isWithin(operation.target, workspace.url) else { return false }
        guard operation.action == .move else { return operation.source == nil }
        guard let source = operation.source, isWithin(source, workspace.url) else { return false }
        return !ArchiveFileSystem.contains(source, in: operation.target) &&
            !ArchiveFileSystem.contains(operation.target, in: source)
    }

    private static func isWithin(_ url: URL, _ root: URL) -> Bool {
        isLocalPath(url) && url.path.utf8.starts(with: (root.path + "/").utf8)
    }

    private static func sameStableOperation(_ expected: ArchiveOperation, _ current: ArchiveOperation) -> Bool {
        var lhs = expected
        var rhs = current
        // These fields are deliberately mutable journal state. All paths, identities,
        // staging locations and the operation reason remain part of the confirmation
        // snapshot and must match exactly.
        lhs.status = .planned
        lhs.undoRequested = false
        lhs.error = nil
        rhs.status = .planned
        rhs.undoRequested = false
        rhs.error = nil
        return lhs == rhs
    }

    private static func validate(
        _ operation: ArchiveDirectoryOperation,
        workspace: ArchiveFolder,
        configuration: ArchiveConfiguration
    ) -> String? {
        guard !configuration.excludesLocation(operation.target) else { return Issue.excludedPath }
        if operation.action != .removeEmpty, containsExclusion(operation.target, in: configuration) {
            return Issue.excludedPath
        }
        switch operation.action {
        case .move:
            guard operation.resultingIdentity != nil, let source = operation.source else { return Issue.missingIdentity }
            guard workspace.directoryPermission?.canCreate == true else { return Issue.permission }
            guard !configuration.excludesLocation(source), !containsExclusion(source, in: configuration) else {
                return Issue.excludedPath
            }
        case .create:
            guard operation.resultingIdentity != nil else { return Issue.missingIdentity }
            guard workspace.directoryPermission?.canRemoveEmpty == true else { return Issue.permission }
        case .removeEmpty:
            guard operation.originalIdentity != nil else { return Issue.missingIdentity }
            guard workspace.directoryPermission?.canCreate == true else { return Issue.permission }
        }
        return nil
    }

    private static func containsExclusion(_ path: URL, in configuration: ArchiveConfiguration) -> Bool {
        let prefix = ArchiveFileSystem.nameKey(path.path) + "/"
        return configuration.exclusions.contains { ArchiveFileSystem.nameKey($0.path).hasPrefix(prefix) }
    }

    private static func uniqueWorkspace(in configuration: ArchiveConfiguration) -> ArchiveFolder? {
        let authorized = configuration.authorizedFolders
        guard authorized.count == 1, let folder = authorized.first,
              folder.role == .workspace,
              let bookmark = folder.bookmark, !bookmark.isEmpty,
              isLocalPath(folder.url) else { return nil }
        return folder
    }

    // A standardized file URL may rewrite /private/var or consult the filesystem.
    // Validate the literal components, retaining the physical path saved in the journal.
    private static func isLocalPath(_ url: URL) -> Bool {
        guard url.isFileURL, url.baseURL == nil, (url.host ?? "").isEmpty,
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return false }
        var path = url.path(percentEncoded: true)[...]
        guard path.first == "/", path.count > 1 else { return false }
        path.removeFirst()
        if path.last == "/" { path.removeLast() }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            guard !part.isEmpty, let decoded = part.removingPercentEncoding else { return false }
            return decoded != "." && decoded != ".." && !decoded.utf8.contains(0) && !decoded.utf8.contains(47)
        }
    }

    private enum Issue {
        static let invalidWorkspace = "无法核对归档工作区授权。"
        static let duplicateRecord = "本批操作记录重复，已停止撤销。"
        static let missingRecord = "本批缺少当前操作记录，已停止撤销。"
        static let missingIdentity = "本批缺少目录身份记录，已停止撤销。"
        static let changedRecord = "本批操作记录已变化，请重新载入后核对。"
        static let incompleteRecord = "本批包含未完成或中断的操作，需先人工核对。"
        static let unsafePath = "本批包含工作区外的路径，已停止撤销。"
        static let excludedPath = "本批包含排除范围内的路径，已停止撤销。"
        static let permission = "当前工作区没有完成本批撤销所需的目录权限。"
        static let duplicatePlan = "批次标识重复，已停止撤销。"
    }
}
