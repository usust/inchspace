import Foundation
import Network
import CryptoKit

nonisolated struct HostsParser: Sendable {
    static let disabledMarker = "# inchspace:disabled "
    private static let protectedPairs: Set<String> = [
        "127.0.0.1 localhost", "::1 localhost", "255.255.255.255 broadcasthost"
    ]

    func parse(_ source: String) -> HostsDocument {
        let endsWithNewline = source.hasSuffix("\n")
        var rawLines = source.components(separatedBy: "\n")
        if endsWithNewline { rawLines.removeLast() }
        var occurrences: [String: Int] = [:]
        let lines = rawLines.enumerated().map { index, raw -> HostsLine in
            guard var entry = parseEntry(raw, id: UUID(), index: index) else { return HostsLine(id: UUID(), raw: raw, entry: nil) }
            let key = ([entry.address] + entry.hostnames).joined(separator: "\t")
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            let digest = SHA256.hash(data: Data("\(key)\n\(occurrence)".utf8))
            let id = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            entry = HostEntry(id: id, address: entry.address, hostnames: entry.hostnames, comment: entry.comment,
                              enabled: entry.enabled, isSystem: entry.isSystem, lineIndex: index)
            return HostsLine(id: id, raw: raw, entry: entry)
        }
        return HostsDocument(lines: lines, endsWithNewline: endsWithNewline)
    }

    func importedEntries(_ text: String) throws -> [HostEntry] {
        guard text.utf8.count <= 2 * 1_024 * 1_024 else { throw HostsError.invalidContent }
        return try validatedBackup(text.replacingOccurrences(of: "\r\n", with: "\n")).entries
    }

    /// A full replacement cannot silently treat unrecognized mappings as harmless comments.
    /// Preserve the original bytes for the subsequent comparison and install.
    func validatedBackup(_ text: String) throws -> HostsDocument {
        guard text.utf8.count <= 2 * 1_024 * 1_024, !text.contains("\0") else { throw HostsError.invalidContent }
        let document = parse(text)
        for (index, line) in document.lines.enumerated() {
            let trimmed = line.raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || (trimmed.hasPrefix("#") && !trimmed.hasPrefix(Self.disabledMarker)) { continue }
            guard let entry = line.entry else { throw HostsError.invalidLine(index + 1) }
            try validate(address: entry.address, hostnames: entry.hostnames)
        }
        guard !document.entries.isEmpty else { throw HostsError.invalidContent }
        return document
    }

    func export(_ entries: [HostEntry]) -> String {
        entries.map { line(address: $0.address, hostnames: $0.hostnames, comment: $0.comment, enabled: $0.enabled) }.joined(separator: "\n")
    }

    func validate(address: String, hostnames: [String]) throws {
        guard IPv4Address(address) != nil || IPv6Address(address) != nil else { throw HostsError.invalidAddress }
        guard !hostnames.isEmpty else { throw HostsError.invalidHostname("") }
        for hostname in hostnames {
            guard hostname.count <= 253, !hostname.hasPrefix("."), !hostname.hasSuffix("."),
                  hostname.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-" && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                  }) else { throw HostsError.invalidHostname(hostname) }
        }
    }

    func line(address: String, hostnames: [String], comment: String, enabled: Bool) -> String {
        let host = ([address] + hostnames).joined(separator: "\t")
        let suffix = comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : " # \(comment.trimmingCharacters(in: .whitespacesAndNewlines))"
        return (enabled ? "" : Self.disabledMarker) + host + suffix
    }

    private func parseEntry(_ raw: String, id: UUID, index: Int) -> HostEntry? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let enabled: Bool
        let content: String
        if trimmed.hasPrefix(Self.disabledMarker) {
            enabled = false; content = String(trimmed.dropFirst(Self.disabledMarker.count))
        } else {
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            enabled = true; content = trimmed
        }
        let split = content.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let fields = split[0].split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count >= 2, IPv4Address(fields[0]) != nil || IPv6Address(fields[0]) != nil else { return nil }
        let comment = split.count == 2 ? String(split[1]).trimmingCharacters(in: .whitespaces) : ""
        let hostnames = Array(fields.dropFirst())
        let system = hostnames.contains { Self.protectedPairs.contains("\(fields[0]) \($0.lowercased())") }
        return HostEntry(id: id, address: fields[0], hostnames: hostnames, comment: comment, enabled: enabled, isSystem: system, lineIndex: index)
    }
}
