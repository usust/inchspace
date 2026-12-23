import Foundation

/// An immutable, names-only snapshot of one completed configuration scan.
nonisolated struct EnvironmentReferences: Sendable {
    private let dependencies: [String: Set<String>]
    private let pathContributors: Set<String>
    let incomplete: Bool
    let tooLarge: Bool

    init(declarations: [String: Set<String>] = [:], pathContributors: Set<String> = [], incomplete: Bool = false) {
        self.incomplete = incomplete
        let graph = Self.build(declarations, pathContributors)
        tooLarge = graph == nil
        dependencies = graph?.edges ?? [:]
        self.pathContributors = graph?.automatic ?? []
    }

    // Decline the entire graph instead of returning misleading partial counts.
    private static func build(_ declarations: [String: Set<String>], _ contributors: Set<String>)
        -> (edges: [String: Set<String>], automatic: Set<String>)? {
        guard declarations.count <= 20_000 else { return nil }
        let byteLimit = 8 * 1_024 * 1_024
        var edges = 0, bytes = 0
        var names = Set<String>()
        for name in declarations.keys {
            bytes += name.utf8.count
            guard name.utf8.count <= 4_096, bytes <= byteLimit else { return nil }
            if EnvironmentVariableService.isValidVariableName(name) { names.insert(name) }
        }
        // A managed PATH addition supplies evidence for the receiving PATH node
        // only. It does not make references to a process-only $PATH eligible.
        let automatic = contributors.intersection(names).subtracting(["PATH"])
        var graph: [String: Set<String>] = [:]
        if !automatic.isEmpty, !names.contains("PATH") { bytes += "PATH".utf8.count }
        for source in automatic.isEmpty ? names : names.union(["PATH"]) {
            var targets = (declarations[source] ?? []).intersection(names)
            if source == "PATH" { targets.formUnion(automatic) }
            edges += targets.count
            bytes += source.utf8.count * targets.count
            for target in targets { bytes += target.utf8.count }
            guard edges <= 100_000, bytes <= byteLimit else { return nil }
            if !targets.isEmpty { graph[source] = targets }
        }
        return (graph, automatic)
    }

    struct Report: Sendable {
        let dependents: Direction
        let dependencies: Direction
    }

    @concurrent func analyze(_ name: String) async throws -> Report {
        try Task.checkCancellation()
        var reverse: [String: Set<String>] = [:]
        for (source, names) in dependencies {
            try Task.checkCancellation()
            for target in names { reverse[target, default: []].insert(source) }
        }
        return try Report(dependents: Direction(name, edges: reverse, reversed: true, automatic: pathContributors),
                          dependencies: Direction(name, edges: dependencies, reversed: false, automatic: pathContributors))
    }

    struct Row: Identifiable, Sendable {
        let id: String
        let depth: Int
        fileprivate let parent: String
    }

    struct Direction: Sendable {
        let rows: [Row]
        let directCount: Int
        let hasCycle: Bool
        private let reversed: Bool
        private let automatic: Set<String>
        private let paths: [String: Row]

        fileprivate init(_ root: String, edges: [String: Set<String>], reversed: Bool, automatic: Set<String>) throws {
            self.reversed = reversed
            self.automatic = automatic
            // Breadth-first discovery gives a stable shortest path. Store a single
            // predecessor per name, not a full copy of the path to every descendant.
            var queue = [root], cursor = 0
            var paths: [String: Row] = [:]
            var incoming = [root: 0]
            while cursor < queue.count {
                try Task.checkCancellation()
                let name = queue[cursor]
                cursor += 1
                let depth = (paths[name]?.depth ?? 0) + 1
                for next in (edges[name] ?? []).sorted() {
                    incoming[next, default: 0] += 1
                    guard next != root, paths[next] == nil else { continue }
                    queue.append(next)
                    paths[next] = Row(id: next, depth: depth, parent: name)
                }
            }
            // Multiple paths meeting at a node do not imply a cycle. Remove all
            // zero-in-degree nodes in the reachable subgraph, including the root.
            var pending = queue.filter { incoming[$0] == 0 }
            var removed = 0
            while let name = pending.popLast() {
                try Task.checkCancellation()
                removed += 1
                for next in edges[name] ?? [] {
                    incoming[next, default: 0] -= 1
                    if incoming[next] == 0 { pending.append(next) }
                }
            }
            hasCycle = removed != queue.count
            self.paths = paths
            rows = paths.values.sorted { ($0.depth, $0.id) < ($1.depth, $1.id) }
            directCount = rows.prefix { $0.depth == 1 }.count
            try Task.checkCancellation()
        }

        struct Chain {
            let names: [String]
            let omitted: Int
            let usesAutomaticPath: Bool
        }

        /// The displayed order always reads as “first references second”. Only
        /// reconstruct the selected path, keeping the first and last four names.
        func chain(to name: String) -> Chain? {
            guard let destination = paths[name] else { return nil }
            var names = [name], current = name
            var usesAutomaticPath = false
            while let step = paths[current] {
                let pair = reversed ? (current, step.parent) : (step.parent, current)
                if pair.0 == "PATH", automatic.contains(pair.1) { usesAutomaticPath = true }
                current = step.parent
                if step.depth <= 4 || destination.depth - step.depth < 3 { names.append(current) }
            }
            if !reversed { names.reverse() }
            return Chain(names: names, omitted: destination.depth + 1 - names.count, usesAutomaticPath: usesAutomaticPath)
        }
    }
}

nonisolated struct EnvironmentReferenceLookup: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let snapshot: EnvironmentReferences
}
