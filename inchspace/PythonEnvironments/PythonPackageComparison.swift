import Foundation
import Observation

nonisolated struct PythonPackageSnapshot: Identifiable, Sendable {
    struct Module: Identifiable, Sendable {
        // A distribution name need not uniquely identify a row in a conflicting group.
        let id: Int
        let name: String
        let version: String
        let key: String

        func matches(_ query: String) -> Bool {
            name.localizedCaseInsensitiveContains(query) || version.localizedCaseInsensitiveContains(query)
                || key.localizedCaseInsensitiveContains(query)
        }
    }

    let id: UUID
    let environmentID: UUID
    let fetchedAt: Date
    let packages: [Module]

    init(id: UUID = UUID(), environmentID: UUID, packages: [PythonInstalledPackage], fetchedAt: Date = .now) {
        self.id = id
        self.environmentID = environmentID
        self.fetchedAt = fetchedAt
        self.packages = packages.enumerated().map { index, package in
            Module(id: index, name: package.name, version: package.version,
                   key: PythonPackageComparison.normalizedKey(package.name))
        }
    }
}

nonisolated struct PythonPackageComparison: Sendable {
    enum Kind: String, Sendable {
        case added = "新增"
        case removed = "移除"
        case versionChanged = "版本变化"
        case conflict = "名称冲突"
    }

    struct Row: Identifiable, Sendable {
        let key: String
        let kind: Kind
        let before: [PythonPackageSnapshot.Module]
        let after: [PythonPackageSnapshot.Module]
        var id: String { key }

        func matches(_ query: String) -> Bool {
            before.contains { $0.matches(query) } || after.contains { $0.matches(query) }
        }
    }

    let rows: [Row]
    private let counts: [Kind: Int]

    func count(_ kind: Kind) -> Int { counts[kind, default: 0] }

    init?(baseline: PythonPackageSnapshot, current: PythonPackageSnapshot) {
        // Fetch identity, not the system clock, distinguishes two completed loads.
        guard baseline.environmentID == current.environmentID, baseline.id != current.id else { return nil }
        let old = Dictionary(grouping: baseline.packages, by: \.key)
        let new = Dictionary(grouping: current.packages, by: \.key)
        let keys = Set(old.keys).union(new.keys).sorted()
        rows = keys.compactMap { key in
            let before = old[key] ?? []
            let after = new[key] ?? []
            let kind: Kind
            if before.count > 1 || after.count > 1 {
                kind = .conflict
            } else if before.isEmpty {
                kind = .added
            } else if after.isEmpty {
                kind = .removed
            } else if before.first?.version != after.first?.version {
                kind = .versionChanged
            } else {
                return nil
            }
            return Row(key: key, kind: kind, before: before, after: after)
        }
        counts = rows.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 }
    }

    /// PEP 503 replaces each run of hyphens, underscores or dots with a single hyphen.
    static func normalizedKey(_ name: String) -> String {
        var result = ""
        result.reserveCapacity(name.utf8.count)
        var separator = false
        for scalar in name.lowercased().unicodeScalars {
            if scalar == "-" || scalar == "_" || scalar == "." {
                if !separator { result.append("-") }
                separator = true
            } else {
                result.unicodeScalars.append(scalar)
                separator = false
            }
        }
        return result
    }
}

/// Owned by one package sheet. Only completed reads can replace the displayed list.
@MainActor @Observable
final class PythonPackageComparisonSession {
    let environmentID: UUID
    private(set) var current: PythonPackageSnapshot?
    private(set) var baseline: PythonPackageSnapshot?
    private(set) var comparison: PythonPackageComparison?
    private(set) var errorMessage: String?
    private var loadToken: UUID?

    init(environmentID: UUID) { self.environmentID = environmentID }

    var loading: Bool { loadToken != nil }
    var canUpdateBaseline: Bool {
        !loading && errorMessage == nil && current != nil && current?.id != baseline?.id
    }

    func beginLoad() -> UUID {
        let token = UUID()
        loadToken = token
        errorMessage = nil
        return token
    }

    @discardableResult
    func accept(_ packages: [PythonInstalledPackage], fetchedAt: Date = .now, token: UUID) -> Bool {
        guard token == loadToken else { return false }
        guard !Task.isCancelled else {
            fail("读取已取消。", token: token)
            return false
        }
        loadToken = nil
        let snapshot = PythonPackageSnapshot(id: token, environmentID: environmentID, packages: packages, fetchedAt: fetchedAt)
        current = snapshot
        comparison = baseline.flatMap { PythonPackageComparison(baseline: $0, current: snapshot) }
        return true
    }

    func fail(_ message: String, token: UUID) {
        guard token == loadToken else { return }
        loadToken = nil
        errorMessage = message
    }

    func invalidate() { loadToken = nil }

    @discardableResult
    func updateBaseline() -> Bool {
        guard canUpdateBaseline else { return false }
        baseline = current
        comparison = nil
        return true
    }

    func clearBaseline() {
        baseline = nil
        comparison = nil
    }
}
