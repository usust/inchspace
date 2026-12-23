import Foundation
import Observation

/// A read-only comparison of the projects as they were when the sheet opened.
/// Keep only resource names and availability, never launch actions or target details.
@MainActor @Observable
final class ProjectComparison: Identifiable {
    enum Filter: String, CaseIterable {
        case all = "全部", onlyA = "仅 A", shared = "共有", onlyB = "仅 B", startup = "启动设置不同"
    }

    enum Startup: Equatable {
        case unlinked, unsupported, unchecked, numbered(Int)

        var title: String {
            switch self {
            case .unlinked: "未关联"
            case .unsupported: "不支持启动"
            case .unchecked: "未勾选"
            case .numbered(let index): "启动项 \(index)"
            }
        }
    }

    struct Row: Identifiable {
        let id: ProjectReference
        let title: String
        let qualifier: String?
        let warning: String?
        let a: Startup
        let b: Startup

        var kind: String {
            switch id.kind {
            case .shortcut: "启动台收藏"
            case .task: "命令任务"
            default: id.kind.page.title
            }
        }

        var scope: Filter { a == .unlinked ? .onlyB : b == .unlinked ? .onlyA : .shared }
        var startupDiffers: Bool { scope == .shared && a != b }

        func matches(_ filter: Filter) -> Bool {
            filter == .all || filter == scope || (filter == .startup && startupDiffers)
        }
    }

    private struct Resource: Equatable {
        let name: String
        let unavailable: Bool
    }

    let id = UUID()
    let source: WorkspaceProject
    let alternatives: [WorkspaceProject]
    let names: [UUID: String]
    private let projects: [WorkspaceProject]
    private let references: Set<ProjectReference>
    private let resources: [ProjectReference: Resource]
    private(set) var target: WorkspaceProject?
    private(set) var rows: [Row] = []

    init?(sourceID: UUID, in store: ProjectStore, catalog: [ProjectResource]) {
        guard !store.loadFailed, store.launching == nil, store.selectedID == sourceID,
              let project = store.projects.first(where: { $0.id == sourceID }) else { return nil }
        source = project
        projects = store.projects
        alternatives = projects.filter { $0.id != sourceID }
        names = WorkspaceProject.displayNames(projects)
        references = Set(projects.flatMap(\.resources))
        resources = Self.labels(for: references, in: catalog)
        if let first = alternatives.first { compare(with: first) }
    }

    private static func labels(for references: Set<ProjectReference>, in catalog: [ProjectResource]) -> [ProjectReference: Resource] {
        var result: [ProjectReference: Resource] = [:]
        for row in catalog where references.contains(row.id) {
            result[row.id] = Resource(name: row.entry.title, unavailable: row.id.kind == .shortcut && row.problem)
        }
        return result
    }

    func isCurrent(in store: ProjectStore, catalog: [ProjectResource]) -> Bool {
        !store.loadFailed && store.launching == nil && store.selectedID == source.id && projects == store.projects &&
            resources == Self.labels(for: references, in: catalog)
    }

    func select(_ targetID: UUID, requestID: UUID, in store: ProjectStore, catalog: [ProjectResource]) -> Bool {
        guard id == requestID, isCurrent(in: store, catalog: catalog),
              let next = alternatives.first(where: { $0.id == targetID }) else { return false }
        compare(with: next)
        return true
    }

    func count(_ filter: Filter) -> Int { rows.count { $0.matches(filter) } }

    private func compare(with other: WorkspaceProject) {
        func settings(_ project: WorkspaceProject) -> [ProjectReference: Startup] {
            var values: [ProjectReference: Startup] = [:]
            for ref in project.resources { values[ref] = ref.launchable ? .unchecked : .unsupported }
            for (index, ref) in project.orderedStartup.enumerated() { values[ref] = .numbered(index + 1) }
            return values
        }
        let a = settings(source), b = settings(other)
        let ordered = source.resources + other.resources.filter { a[$0] == nil }
        // Number ambiguous and missing names once, before the user filters the list.
        let groups = ordered.map { "\($0.kind.rawValue)\u{1f}\(resources[$0]?.name.lowercased() ?? "")" }
        let totals = Dictionary(grouping: groups, by: { $0 }).mapValues(\.count)
        var positions: [String: Int] = [:]
        rows = zip(ordered, groups).map { ref, group in
            let resource = resources[ref]
            let total = totals[group, default: 1]
            positions[group, default: 0] += 1
            let qualifier = total > 1 ? "\(positions[group, default: 0])/\(total)" : nil
            let warning = resource == nil ? "关联失效" : resource?.unavailable == true ? "需重新定位" : nil
            return Row(id: ref, title: resource?.name ?? "未找到资源", qualifier: qualifier, warning: warning,
                       a: a[ref] ?? .unlinked, b: b[ref] ?? .unlinked)
        }
        target = other
    }
}
