import CryptoKit
import Foundation

/// A review is an immutable pair of snapshots. Neither the text shown on screen nor a
/// path alone can authorize replacing a later revision.
nonisolated struct RemoteFileComparison: Identifiable, Sendable {
    let id = UUID()
    let documentID: UUID
    let item: FileItem
    let local: Data
    let remote: Data
    let localDigest: SHA256.Digest
    let remoteDigest: SHA256.Digest
    let difference: RemoteTextDifference
}

nonisolated struct RemoteTextDifference: Sendable {
    enum Kind: String, Sendable { case same = "相同", added = "新增", removed = "删除", changed = "更改" }
    struct Row: Identifiable, Sendable {
        let id: Int
        let remote: Int?
        let local: Int?
        let kind: Kind
    }
    let remote: [String]
    let local: [String]
    let segmented: Bool
    let escapesLiteralMarkers: Bool
    private(set) var rows: [Row] = []
    private(set) var hunks: [Int] = []
    private(set) var counts: [Kind: Int] = [:]

    /// Bound memory for long log files and generated one-line text. Every byte remains
    /// represented. Compare original UTF-8, including normalized spellings and CRLF.
    @concurrent static func compare(remote: Data, local: Data) async throws -> Self {
        let segmented = [remote, local].contains { bytes in
            var lines = 0, length = 0
            for byte in bytes {
                if byte == 10 { lines += 1; length = 0 } else { length += 1 }
                if lines > 50_000 || length > 4096 { return true }
            }
            return false
        }
        func pieces(_ data: Data) -> [Data] {
            guard !data.isEmpty else { return [] }
            if !segmented { return data.split(separator: 10, omittingEmptySubsequences: false).map { Data($0) } }
            var items: [Data] = []
            var index = data.startIndex
            while index < data.endIndex {
                var end = min(index + 1024, data.endIndex)
                while end < data.endIndex && data[end] & 0xc0 == 0x80 { end += 1 }
                items.append(Data(data[index..<end]))
                index = end
            }
            return items
        }
        // Use one convention for both columns. Escape the opening bracket too so
        // an existing string like ⟦↵⟧ cannot be mistaken for a literal ↵.
        let escapesLiteralMarkers = [remote, local].contains { bytes in
            bytes.range(of: Data("␍".utf8)) != nil || bytes.range(of: Data("↵".utf8)) != nil
        }
        func display(_ data: Data) -> String {
            let text = String(decoding: data, as: UTF8.self)
            guard escapesLiteralMarkers || text.utf8.contains(13) || (segmented && text.utf8.contains(10)) else { return text }
            var rendered = ""
            rendered.reserveCapacity(data.count)
            // Iterate scalars so CRLF and a marker with a variation selector are handled literally.
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\r": rendered += "␍"
                case "\n" where segmented: rendered += "↵"
                case "␍": rendered += "⟦␍⟧"
                case "↵": rendered += "⟦↵⟧"
                case "⟦" where escapesLiteralMarkers: rendered += "⟦⟦"
                default: rendered.unicodeScalars.append(scalar)
                }
            }
            return rendered
        }
        let old = pieces(remote), new = pieces(local)
        var result = Self(remote: old.map(display), local: new.map(display), segmented: segmented,
                          escapesLiteralMarkers: escapesLiteralMarkers)
        try Task.checkCancellation()
        let anchors = try orderedMatches(old, new)
        var i = 0, j = 0
        for (left, right) in anchors + [(old.count, new.count)] {
            try Task.checkCancellation()
            if i != left || j != right { result.hunks.append(result.rows.count) }
            while i < left || j < right {
                let l = i < left ? i : nil, r = j < right ? j : nil
                let kind: Kind = l == nil ? .added : (r == nil ? .removed : .changed)
                result.rows.append(Row(id: result.rows.count, remote: l, local: r, kind: kind))
                result.counts[kind, default: 0] += 1
                if l != nil { i += 1 }
                if r != nil { j += 1 }
            }
            if left < old.count {
                result.rows.append(Row(id: result.rows.count, remote: left, local: right, kind: .same))
                i += 1; j += 1
            }
        }
        return result
    }

    // Trim equal edges before computing the shortest edit script. For large unrelated
    // regions, use ordered unique-line anchors so worst-case work stays bounded.
    private static func orderedMatches(_ old: [Data], _ new: [Data]) throws -> [(Int, Int)] {
        var prefix = 0, suffix = 0
        let length = min(old.count, new.count)
        while prefix < length && old[prefix] == new[prefix] { prefix += 1 }
        while suffix < length - prefix && old[old.count - suffix - 1] == new[new.count - suffix - 1] { suffix += 1 }
        var matches = (0..<prefix).map { ($0, $0) }
        let a = prefix..<(old.count - suffix), b = prefix..<(new.count - suffix)
        if a.count + b.count <= 1200 {
            let difference = new[b].difference(from: old[a])
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in difference {
                switch change {
                case .remove(let offset, _, _): removed.insert(prefix + offset)
                case .insert(let offset, _, _): inserted.insert(prefix + offset)
                }
            }
            matches += zip(a.filter { !removed.contains($0) }, b.filter { !inserted.contains($0) })
        } else {
            // Match unique lines in order. The greedy extension recovers repeated lines
            // around each match without expanding the edit graph for huge log rewrites.
            var positions: [Data: Int] = [:]
            for j in b { positions[new[j]] = positions[new[j]] == nil ? j : -1 }
            var next = prefix
            for i in a {
                try Task.checkCancellation()
                guard next < b.upperBound else { break }
                if old[i] == new[next] { matches.append((i, next)); next += 1 }
                else if let j = positions[old[i]], j >= next { matches.append((i, j)); next = j + 1 }
            }
        }
        matches += (0..<suffix).map { (old.count - suffix + $0, new.count - suffix + $0) }
        return matches
    }
}
