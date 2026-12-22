import Foundation

nonisolated struct ArchiveExclusionRules: Codable, Equatable, Sendable {
    var extensions: [String] = []
    var keywords: [String] = []
    var maxBytes: Int64?

    var count: Int { extensions.count + keywords.count + (maxBytes == nil ? 0 : 1) }

    static func parse(extensions: String, keywords: String, maximumMB: String) throws -> Self {
        func values(_ text: String, isExtension: Bool) throws -> [String] {
            let separators = CharacterSet(charactersIn: ",，、\n").union(isExtension ? .whitespaces : [])
            var result: [String] = []
            for part in text.components(separatedBy: separators) {
                var item = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.isEmpty else { continue }
                if isExtension {
                    if item.hasPrefix("*.") { item.removeFirst(2) }
                    else if item.hasPrefix(".") { item.removeFirst() }
                    item = item.lowercased()
                }
                guard !item.isEmpty, !item.contains("/"), item.utf8.count <= 255,
                      !isExtension || (!item.contains("*") && !item.hasSuffix(".")) else {
                    throw ArchiveError("请填写有效的扩展名或文件名关键词，目录请单独选择。")
                }
                if !result.contains(where: { $0.caseInsensitiveCompare(item) == .orderedSame }) { result.append(item) }
            }
            return result
        }
        let size = maximumMB.trimmingCharacters(in: .whitespacesAndNewlines)
        var maxBytes: Int64?
        if !size.isEmpty {
            guard let mb = Int64(size), mb > 0, mb <= Int64.max / 1_000_000 else {
                throw ArchiveError("大小上限应为正整数，留空表示不限制。")
            }
            maxBytes = mb * 1_000_000
        }
        return Self(extensions: try values(extensions, isExtension: true), keywords: try values(keywords, isExtension: false), maxBytes: maxBytes)
    }

    func excludes(_ url: URL, size: Int64?) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if extensions.contains(where: { name.hasSuffix("." + $0.lowercased()) }) ||
            keywords.contains(where: { name.contains($0.lowercased()) }) { return true }
        guard let maxBytes else { return false }
        // Never pass a file of unknown size to the planner under a size rule.
        return (size ?? (try? ArchiveFileSystem.quickFingerprint(url).size) ?? .max) > maxBytes
    }
}

nonisolated extension ArchiveConfiguration {
    var exclusionCount: Int { exclusions.count + (exclusionRules?.count ?? 0) }

    func excludesLocation(_ url: URL) -> Bool {
        let excluded = exclusions
        guard !excluded.isEmpty else { return false }
        let path = ArchiveFileSystem.nameKey(url.path)
        return excluded.contains {
            let prefix = ArchiveFileSystem.nameKey($0.path)
            return path == prefix || path.hasPrefix(prefix + "/")
        }
    }

    func excludesFile(_ url: URL, size: Int64? = nil) -> Bool {
        excludesLocation(url) || exclusionRules?.excludes(url, size: size) == true
    }

    /// Shared by audits, folder summaries and sibling samples. Fail closed for unreadable files and links.
    func permitsSample(_ url: URL) -> Bool {
        guard !excludesLocation(url), let info = try? ArchiveFileSystem.quickFingerprint(url) else { return false }
        return exclusionRules?.excludes(url, size: info.size) != true
    }

    /// A directory rename also moves every descendant, including hidden files absent from AI inventories.
    func validateSubtreeMove(_ source: URL, to target: URL) throws {
        guard exclusionCount > 0 else { return }
        let refusal = ArchiveError("文件夹含排除项或无法完整检查，已保留原位置。")
        let from = ArchiveFileSystem.nameKey(source.path) + "/"
        let to = ArchiveFileSystem.nameKey(target.path) + "/"
        guard !exclusions.contains(where: {
            let path = ArchiveFileSystem.nameKey($0.path) + "/"
            return path.hasPrefix(from) || path.hasPrefix(to)
        }) else { throw refusal }
        guard let exclusionRules, exclusionRules.count > 0 else { return }
        var failed = false
        guard let entries = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            errorHandler: { _, _ in failed = true; return false }) else { throw refusal }
        for case let item as URL in entries {
            try Task.checkCancellation()
            let values = try item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values.isRegularFile == true && exclusionRules.excludes(item, size: values.fileSize.map(Int64.init)) { throw refusal }
        }
        if failed { throw refusal }
    }
}
