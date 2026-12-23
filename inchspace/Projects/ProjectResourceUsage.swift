import Foundation

/// A read-only index of the saved direct associations across the project library.
nonisolated struct ProjectResourceUsage: Identifiable, Sendable {
    struct Label: Sendable {
        let id: ProjectReference
        let title: String
        let relocate: Bool

        init(id: ProjectReference, title: String, relocate: Bool = false) {
            self.id = id
            self.title = title
            self.relocate = relocate
        }
    }

    enum Status: Equatable, Sendable {
        case listed, unknown, unlisted, relocate, duplicate
    }

    struct Link: Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
        /// Both positions include unresolved references, counting from one.
        let position: Int
        let startupNumber: Int?
    }

    struct Row: Identifiable, Equatable, Sendable {
        let id: ProjectReference
        let title: String
        let qualifier: String?
        let status: Status
        let links: [Link]
        let startupCount: Int
    }

    struct Snapshot: Equatable, Sendable {
        fileprivate struct Project: Equatable, Sendable {
            let id: UUID
            let name: String
            let resources: [ProjectReference]
            let startup: Set<ProjectReference>
        }

        fileprivate struct Resource: Equatable, Sendable {
            var title = "名称不可用"
            let status: Status
        }

        fileprivate let projects: [Project]
        fileprivate let resources: [ProjectReference: Resource]

        init(projects: [WorkspaceProject], labels: [Label], unknown: Set<ProjectReference.Kind>) {
            var resources: [ProjectReference: Resource] = [:]
            resources.reserveCapacity(projects.first?.resources.count ?? 0)
            self.projects = projects.map { project in
                for ref in project.resources where resources[ref] == nil {
                    resources[ref] = Resource(status: unknown.contains(ref.kind) ? .unknown : .unlisted)
                }
                return Project(id: project.id, name: Self.safeName(project.name),
                               resources: project.resources, startup: project.startup)
            }
            for label in labels {
                guard let status = resources[label.id]?.status, status != .unknown else { continue }
                if status != .unlisted {
                    // Neither occurrence of a duplicate ID is authoritative.
                    resources[label.id] = Resource(status: .duplicate)
                } else {
                    let relocate = label.id.kind == .shortcut && label.relocate
                    resources[label.id] = Resource(title: Self.safeName(label.title), status: relocate ? .relocate : .listed)
                }
            }
            self.resources = resources
        }

        /// Names can themselves contain paths, URLs, identifiers or control sequences.
        /// Apply the same limits as the configuration comparison before indexing or numbering.
        private static func safeName(_ value: String) -> String {
            guard value.utf8.count <= 192, value.unicodeScalars.count <= 48,
                  value.unicodeScalars.allSatisfy({ scalar in
                      if scalar.properties.isDefaultIgnorableCodePoint { return false }
                      switch scalar.properties.generalCategory {
                      case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter, .decimalNumber: return true
                      default: return " _-+·()（）".unicodeScalars.contains(scalar)
                      }
                  }) else { return "名称已隐藏" }
            let name = value.hasPrefix(" ") || value.hasSuffix(" ") ? value.trimmingCharacters(in: .whitespaces) : value
            if name.utf8.count == 36, UUID(uuidString: name) != nil { return "名称已隐藏" }
            return name.isEmpty ? "未命名" : name
        }
    }

    let id: UUID
    let projectCount: Int
    let associationCount: Int
    let startupCount: Int
    let rows: [Row]

    init(id: UUID = UUID(), projectCount: Int, associationCount: Int, startupCount: Int, rows: [Row]) {
        self.id = id
        self.projectCount = projectCount
        self.associationCount = associationCount
        self.startupCount = startupCount
        self.rows = rows
    }

    private struct Name: Hashable {
        let kind: ProjectReference.Kind
        let title: String
    }

    private struct Group {
        var links: [Link] = []
        var startupCount = 0
    }

    @concurrent static func build(_ snapshot: Snapshot) async throws -> Self {
        try Task.checkCancellation()
        var projectNames: [String: Int] = [:]
        var projectIDs = Set<UUID>()
        for project in snapshot.projects {
            try Task.checkCancellation()
            guard projectIDs.insert(project.id).inserted else { throw CocoaError(.fileReadCorruptFile) }
            projectNames[project.name.lowercased(), default: 0] += 1
        }

        var projectPositions: [String: Int] = [:]
        var groups: [ProjectReference: Group] = [:]
        var order: [ProjectReference] = []
        var associationCount = 0, startupCount = 0
        for project in snapshot.projects {
            try Task.checkCancellation()
            let key = project.name.lowercased()
            let total = projectNames[key, default: 1]
            projectPositions[key, default: 0] += 1
            let name = total > 1 ? "\(project.name) · \(projectPositions[key, default: 0])/\(total)" : project.name
            var number = 0
            for (index, ref) in project.resources.enumerated() {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                guard groups[ref]?.links.last?.id != project.id else { throw CocoaError(.fileReadCorruptFile) }
                if groups[ref] == nil { order.append(ref) }
                let startup = project.startup.contains(ref)
                if startup {
                    guard ref.kind == .task || ref.kind == .shortcut else { throw CocoaError(.fileReadCorruptFile) }
                    number += 1
                    groups[ref, default: Group()].startupCount += 1
                }
                groups[ref, default: Group()].links.append(Link(id: project.id, name: name, position: index + 1,
                                                                startupNumber: startup ? number : nil))
            }
            guard number == project.startup.count else { throw CocoaError(.fileReadCorruptFile) }
            associationCount += project.resources.count
            startupCount += number
        }

        // Qualifiers follow the first occurrence in the whole library, before ranking or filtering.
        var names: [Name: Int] = [:], positions: [Name: Int] = [:]
        for (ref, resource) in snapshot.resources {
            try Task.checkCancellation()
            names[Name(kind: ref.kind, title: resource.title.lowercased()), default: 0] += 1
        }
        var rows: [Row] = []
        rows.reserveCapacity(order.count)
        for ref in order {
            try Task.checkCancellation()
            guard let resource = snapshot.resources[ref], let group = groups[ref] else { throw CocoaError(.fileReadCorruptFile) }
            let key = Name(kind: ref.kind, title: resource.title.lowercased())
            let total = names[key, default: 1]
            positions[key, default: 0] += 1
            let qualifier = total > 1 ? "\(positions[key, default: 0])/\(total)" : nil
            rows.append(Row(id: ref, title: resource.title, qualifier: qualifier, status: resource.status,
                            links: group.links, startupCount: group.startupCount))
        }
        // Swift's stable sort keeps the original association order for ties.
        rows.sort { $0.links.count > $1.links.count }
        try Task.checkCancellation()
        return Self(projectCount: snapshot.projects.count, associationCount: associationCount,
                    startupCount: startupCount, rows: rows)
    }
}
