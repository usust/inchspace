import Darwin
import Foundation

struct FileSyncPreviewRequest: Identifiable {
    let id = UUID()
    let task: FileSyncTask
    let server: Server
    let saved: FileSyncTask?

    func matches(_ current: FileSyncTask?, servers: [Server]) -> Bool {
        guard task.serverID == server.id, current == saved, server.jumpHostID == nil,
              let live = server.savedConnection(in: servers), live.credentialID == server.credentialID,
              live.host.utf8.elementsEqual(server.host.utf8), live.user.utf8.elementsEqual(server.user.utf8),
              live.port == server.port else { return false }
        // String equality accepts canonically equivalent spellings. The remote
        // filesystem and rsync patterns may treat those bytes as different names.
        guard let current, let saved else { return true }
        return current.remotePath.utf8.elementsEqual(saved.remotePath.utf8) &&
            current.localPath.utf8.elementsEqual(saved.localPath.utf8) && current.excludes.utf8.elementsEqual(saved.excludes.utf8)
    }
}

/// A dry run reports the source sizes of files that would be copied, not network
/// traffic (rsync may send only the differences). Never use paths as instructions.
nonisolated struct FileSyncPreview: Sendable {
    static let prefix = "INCH|"
    static let pageSize = 100

    enum Kind: String, Sendable, CaseIterable { case add = "新增", replace = "覆盖", delete = "删除", metadata = "属性变更" }
    struct Change: Identifiable, Sendable {
        let id: Int
        let kind: Kind
        let path: String
        let bytes: Int64?
    }

    private(set) var changes: [Change] = []
    private(set) var counts: [Kind: Int] = [:]
    private(set) var totalBytes: Int64 = 0
    private(set) var hasSourceSizes = false
    private(set) var note: String?
    var count: Int { counts.values.reduce(0, +) }

    struct Page: Sendable {
        let rows: ArraySlice<Change>
        let index: Int
        let pages: Int
        let count: Int
    }

    func page(_ number: Int, matching text: String, kind: Kind?) -> Page {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty && kind == nil ? changes : changes.filter {
            (kind == nil || kind == $0.kind) && (query.isEmpty || $0.path.localizedStandardContains(query))
        }
        let pages = max(1, (matches.count + Self.pageSize - 1) / Self.pageSize)
        let index = min(max(0, number), pages - 1)
        let rows = matches.dropFirst(index * Self.pageSize).prefix(Self.pageSize)
        return Page(rows: rows, index: index, pages: pages, count: matches.count)
    }

    @concurrent static func summary(_ output: String) async -> (count: Int, log: String) {
        let count = output.split(whereSeparator: \.isNewline).count { line in
            if line.hasPrefix("*deleting ") || line.hasPrefix("deleting ") { return true }
            guard let match = line.firstMatch(of: #/^([<>ch.])[fdLDS]([cstTpoguax+?. ]{7,9})\s/#),
                  line[match.range.upperBound...] != "./" else { return false }
            return match.1 != "." || match.2.contains { $0 != "." && $0 != " " }
        }
        return (count, String(output.suffix(12000)))
    }

    @concurrent static func parse(_ output: String, destination: URL? = nil) async throws -> Self {
        let root: Int32? = try destination.map { url in
            guard url.isFileURL else { throw invalid }
            let path = url.path
            let canonical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
            let fd = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw invalid }
            return fd
        }
        defer { if let root { close(root) } }
        var report = Self()
        var lines = output.startIndex
        while lines < output.endIndex {
            try Task.checkCancellation()
            let end = output[lines...].firstIndex(of: "\n") ?? output.endIndex
            let line = output[lines..<end]
            lines = end == output.endIndex ? end : output.index(after: end)
            if line.isEmpty { continue }
            // Apple's openrsync emits deletions outside --out-format, even with -i.
            if line.hasPrefix("*deleting ") || line.hasPrefix("deleting ") {
                try report.add(.delete, path: line.dropFirst(line.hasPrefix("*") ? "*deleting ".count : "deleting ".count), bytes: nil)
            } else if line.hasPrefix("*deleting") || line == "deleting" {
                throw invalid
            } else if line.hasPrefix(prefix) {
                let fields = line.dropFirst(prefix.count).split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count == 3, fields[0].count >= 2 else { throw invalid }
                let code = fields[0], path = fields[2]
                if code.hasPrefix("*deleting") {
                    try report.add(.delete, path: path, bytes: nil)
                    continue
                }
                guard let size = Int64(fields[1]), size >= 0 else { throw invalid }
                if path == "./" { continue }
                let copiesFile = code.hasPrefix(">f") || code.hasPrefix("<f")
                let kind: Kind
                if code.hasSuffix("+++") {
                    // openrsync reports a type change (file ↔ directory) as a creation,
                    // even when the existing local object will be removed without --delete.
                    kind = try root.map { try creationKind(path, in: $0) } ?? .add
                } else { kind = copiesFile ? .replace : .metadata }
                try report.add(kind, path: path, bytes: copiesFile ? size : nil)
            } else if report.note == nil {
                report.note = String(line.prefix(240))
            }
        }
        // Stable within each group. Keep risky operations visible even on a large first pull.
        let ordered: [Kind] = [.delete, .replace, .add, .metadata]
        report.changes = ordered.flatMap { kind in report.changes.filter { $0.kind == kind } }
        return report
    }

    /// Read metadata relative to the selected directory only. rsync escapes control
    /// characters and literal octal escapes as \#ooo even with --8-bit-output.
    private static func creationKind(_ path: Substring, in root: Int32) throws -> Kind {
        var raw = path.utf8[...]
        var bytes = [UInt8]()
        while let first = raw.popFirst() {
            if first == 92, raw.first == 35, raw.count >= 4,
               let byte = UInt8(String(decoding: raw.dropFirst().prefix(3), as: UTF8.self), radix: 8) {
                bytes.append(byte)
                raw = raw.dropFirst(4)
            } else { bytes.append(first) }
        }
        if bytes.last == 47 { bytes.removeLast() }
        guard let name = String(bytes: bytes, encoding: .utf8), FileSyncHistory.validPath(name) else { throw invalid }
        var info = stat()
        if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 { return .replace }
        switch errno {
        case ENOENT, ENOTDIR: return .add
        case ELOOP: return .replace
        default: throw invalid
        }
    }

    private mutating func add(_ kind: Kind, path: Substring, bytes: Int64?) throws {
        guard !path.isEmpty, totalBytes <= Int64.max - (bytes ?? 0) else { throw Self.invalid }
        counts[kind, default: 0] += 1
        if let bytes {
            totalBytes += bytes
            hasSourceSizes = true
        }
        changes.append(Change(id: changes.count, kind: kind, path: String(path), bytes: bytes))
    }

    private static var invalid: RemoteFileError { .processFailed("无法完整读取变更清单，请检查同步目录后重新预览。") }
}
