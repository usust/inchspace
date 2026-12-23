import Foundation
import Network

/// Local review of one successfully loaded snapshot. Each alias is an occurrence,
/// but a source line is displayed only once within a group.
nonisolated struct HostsMappingReview: Sendable {
    static let limit = 100_000
    enum ReviewError: Error { case oversized }
    enum Family: String, Sendable { case ipv4 = "IPv4", ipv6 = "IPv6" }
    enum Filter: String, CaseIterable, Sendable { case all = "全部", duplicate = "重复", multiple = "多地址" }

    struct Match: Identifiable, Sendable {
        let lineIndex: Int
        let alias: String
        var count = 1
        var id: Int { lineIndex }
    }

    struct Group: Identifiable, Sendable {
        let id: Int
        let hostname: String
        let family: Family
        private(set) var matches: [Match] = []
        private(set) var duplicateCount = 0
        private(set) var addressCount = 0

        fileprivate mutating func add(line: Int, alias: String, newAddress: Bool) {
            if matches.last?.lineIndex == line { matches[matches.count - 1].count += 1 }
            else { matches.append(Match(lineIndex: line, alias: alias)) }
            if newAddress { addressCount += 1 } else { duplicateCount += 1 }
        }

        func includes(_ filter: Filter) -> Bool {
            switch filter {
            case .all: true
            case .duplicate: duplicateCount > 0
            case .multiple: addressCount > 1
            }
        }
    }

    struct Line: Identifiable, Sendable {
        let number: Int
        let address: String
        let raw: String
        let isSystem: Bool
        var id: Int { number }

        /// Only paginate a long line on demand. A single line can supply thousands of groups.
        @concurrent func segments() async throws -> [String] {
            var result: [String] = []
            var remaining = raw.unicodeScalars[...]
            while !remaining.isEmpty {
                try Task.checkCancellation()
                let next = remaining.prefix(256)
                result.append(String(next))
                remaining = remaining[next.endIndex...]
            }
            return result
        }
    }

    let lines: [Line]
    let groups: [Group]
    let duplicates: Int
    let multiple: Int

    private struct Key: Hashable { let name: String; let family: Family }
    private struct Pair: Hashable { let group: Int; let address: Int }
    private struct Address: Hashable {
        let family: Family
        let bytes: Data
        let scope: String?

        init?(_ text: String) {
            // Compare literal zone identifiers separately. Resolving an interface
            // name here would depend on the current machine's network interfaces.
            let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            guard let literal = parts.first else { return nil }
            scope = parts.count == 2 ? String(parts[1]) : nil
            if let v4 = IPv4Address(String(literal)) {
                family = .ipv4
                bytes = v4.rawValue
            } else if let v6 = IPv6Address(String(literal)) {
                family = .ipv6
                bytes = v6.rawValue
            } else { return nil }
        }
    }

    @concurrent static func analyze(_ document: HostsDocument) async throws -> Self {
        try Task.checkCancellation()
        var lines: [Line] = []
        var groups: [Group] = []
        var keys: [Key: Int] = [:]
        var addresses: [Address: Int] = [:]
        var seen = Set<Pair>()
        var occurrences = 0
        var duplicates = 0
        var multiple = 0
        for (index, line) in document.lines.enumerated() {
            try Task.checkCancellation()
            guard let entry = line.entry, entry.enabled, !entry.hostnames.isEmpty,
                  let address = Address(entry.address) else { continue }
            guard entry.hostnames.count <= limit - occurrences else { throw ReviewError.oversized }
            occurrences += entry.hostnames.count
            // Intern once per line so a long scoped address is not hashed for every alias.
            let addressID = addresses[address] ?? addresses.count
            if addressID == addresses.count { addresses[address] = addressID }
            let lineIndex = lines.count
            lines.append(Line(number: index + 1, address: entry.address, raw: line.raw, isSystem: entry.isSystem))
            for hostname in entry.hostnames {
                try Task.checkCancellation()
                let key = Key(name: hostname.lowercased(), family: address.family)
                let id = keys[key] ?? groups.count
                if id == groups.count {
                    keys[key] = id
                    groups.append(Group(id: id, hostname: hostname, family: address.family))
                }
                let inserted = seen.insert(Pair(group: id, address: addressID)).inserted
                groups[id].add(line: lineIndex, alias: hostname, newAddress: inserted)
                if !inserted { duplicates += 1 }
                else if groups[id].addressCount == 2 { multiple += 1 }
            }
        }
        let flagged = groups.filter { $0.duplicateCount > 0 || $0.addressCount > 1 }
        try Task.checkCancellation()
        return Self(lines: lines, groups: flagged, duplicates: duplicates, multiple: multiple)
    }

    @concurrent func matching(_ filter: Filter, search: String) async throws -> [Group] {
        try Task.checkCancellation()
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if filter == .all && query.isEmpty { return groups }
        var addressHits = Set<Int>()
        if !query.isEmpty {
            for (index, line) in lines.enumerated() {
                try Task.checkCancellation()
                if line.address.localizedCaseInsensitiveContains(query) { addressHits.insert(index) }
            }
        }
        return try groups.filter { group in
            try Task.checkCancellation()
            guard group.includes(filter) else { return false }
            return query.isEmpty || group.hostname.localizedCaseInsensitiveContains(query)
                || group.matches.contains { addressHits.contains($0.lineIndex) }
        }
    }
}
