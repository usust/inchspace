import Foundation

/// The batch retains its operation for retries. Keep the original targets for both attempts.
@MainActor struct LaunchpadBatchOpen {
    private let items: [UUID: LaunchItem]

    init(_ selection: [LaunchEntry]) {
        var items: [UUID: LaunchItem] = [:]
        for case let .item(item) in selection { items[item.id] = item }
        self.items = items
    }

    func run(_ id: UUID, in repository: LaunchpadRepository,
             using open: @MainActor (LaunchItem) async throws -> Void) async throws {
        let changed = AppBatchSkip("入口已变化，请重新选择")
        guard let item = items[id], repository.stillTargets(item) else { throw changed }
        do {
            try await open(item)
        } catch {
            guard repository.stillTargets(item) else { throw changed }
            repository.markUnavailable(itemID: id)
            throw error
        }
        guard repository.stillTargets(item) else { throw changed }
        repository.markOpened(itemID: id)
    }
}
