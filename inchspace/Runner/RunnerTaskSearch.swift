import Foundation

struct RunnerTaskFilter: Equatable {
    enum Status: String, CaseIterable {
        case all = "全部状态", active = "活动中", failed = "失败", stopped = "已停止"

        func includes(_ state: RunnerTaskState) -> Bool {
            switch self {
            case .all: true
            case .active: state.isActive
            case .failed: state == .failed
            case .stopped: state == .stopped
            }
        }
    }

    var query = ""
    var status: Status = .all
    var active: Bool { status != .all || query.contains { !$0.isWhitespace } }

    func results(in store: RunnerStore, favoritesOnly: Bool, revealing id: UUID?) -> RunnerTaskResults {
        RunnerTaskResults(sections: store.taskSections(favoritesOnly: favoritesOnly, including: id),
                          filter: self, favoritesOnly: favoritesOnly, revealing: id) { store.snapshots[$0]?.state }
    }
}

/// Keep the existing group order, even when a global route reveals a task outside the filter.
struct RunnerTaskResults {
    private(set) var sections: [RunnerTaskSection] = []
    private(set) var count = 0
    private(set) var onlyMatch: UUID?
    private(set) var extraID: UUID?

    init(sections: [RunnerTaskSection], filter: RunnerTaskFilter, favoritesOnly: Bool, revealing id: UUID?,
         state: (UUID) -> RunnerTaskState?) {
        let words = filter.query.split(whereSeparator: \.isWhitespace).map(String.init)
        let filtering = filter.status != .all || !words.isEmpty
        if !filtering && id == nil {
            self.sections = sections
            count = sections.reduce(0) { $0 + $1.tasks.count }
            if count == 1 { onlyMatch = sections.lazy.flatMap(\.tasks).first?.id }
            return
        }
        // taskSections falls back to all tasks when the last favorite is removed.
        let favorites = favoritesOnly && sections.contains { $0.tasks.contains(where: \.isFavorite) }
        for section in sections {
            let visible = section.tasks.filter { task in
                let matched = (!favorites || task.isFavorite)
                    && (filter.status == .all || filter.status.includes(state(task.id) ?? .stopped))
                    && words.allSatisfy { word in
                        task.name.localizedCaseInsensitiveContains(word)
                            || section.title.localizedCaseInsensitiveContains(word)
                            || task.port.map { String($0).contains(word) } == true
                    }
                if matched {
                    count += 1
                    onlyMatch = count == 1 ? task.id : nil
                } else if task.id == id {
                    extraID = task.id
                }
                return matched || task.id == id
            }
            if !filtering || !visible.isEmpty {
                self.sections.append(RunnerTaskSection(group: section.group, tasks: visible))
            }
        }
    }

    func matches(in section: RunnerTaskSection) -> [RunnerTask] {
        guard let extraID else { return section.tasks }
        return section.tasks.filter { $0.id != extraID }
    }
}
