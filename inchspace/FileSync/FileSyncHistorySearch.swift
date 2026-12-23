import Foundation

extension FileSyncVersion {
    nonisolated var versionLabel: String {
        "\(date.formatted(date: .numeric, time: .standard)) · \(id.uuidString.prefix(8))"
    }
}

extension FileSyncVersion.Entry {
    nonisolated func status(complete: Bool) -> String {
        if !complete { return deleted ? "中断前副本 · 已删除" : "中断前副本" }
        return deleted ? "已删除" : "已更改"
    }
}

/// Only manifest metadata from the current task scope is searchable. Never read
/// file contents or retain an extra copy of all matching entries in the view.
nonisolated struct FileSyncHistorySearch: Sendable {
    struct Request: Equatable, Sendable {
        let revision: UUID
        let term: String
        let page: Int

        init(revision: UUID, term: String, page: Int) {
            self.revision = revision
            self.term = term.trimmingCharacters(in: .whitespacesAndNewlines)
            self.page = max(0, page)
        }
    }

    struct Hit: Identifiable, Sendable {
        struct ID: Hashable, Sendable {
            let version: UUID
            let entry: UUID
        }
        let id: ID
        let name: String
        let versionLabel: String
        let originalDirectory: String
        let path: String
        let status: String
        let bytes: Int64

        func resolve(in versions: [FileSyncVersion]) -> FileSyncVersion? {
            guard let version = versions.first(where: { $0.id == id.version }),
                  version.entries.contains(where: { $0.id == id.entry && $0.path.utf8.elementsEqual(path.utf8) }) else { return nil }
            return version
        }
    }

    static let pageSize = 50
    let request: Request
    private(set) var hits: [Hit] = []
    private(set) var count = 0
    private(set) var versionCount = 0
    var pages: Int { count == 0 ? 0 : (count - 1) / Self.pageSize + 1 }

    @concurrent static func search(_ versions: [FileSyncVersion], request: Request) async throws -> Self {
        try Task.checkCancellation()
        var result = Self(request: request)
        guard !request.term.isEmpty else { return result }
        for version in versions.sorted(by: { $0.date > $1.date }) {
            let previous = result.count
            lazy var label = version.versionLabel
            for (index, entry) in version.entries.enumerated() {
                if index.isMultiple(of: 128) { try Task.checkCancellation() }
                guard entry.path.localizedStandardContains(request.term) else { continue }
                if result.count / pageSize == request.page {
                    result.hits.append(Hit(id: .init(version: version.id, entry: entry.id), name: version.name,
                                           versionLabel: label, originalDirectory: version.originalDirectory, path: entry.path,
                                           status: entry.status(complete: version.complete), bytes: entry.bytes))
                }
                result.count += 1
            }
            if result.count > previous { result.versionCount += 1 }
        }
        try Task.checkCancellation()
        return result
    }
}
