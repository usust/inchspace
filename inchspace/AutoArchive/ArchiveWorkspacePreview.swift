import Foundation

/// One previously authorized workspace. A single run carries this identity across actor hops,
/// so changing a bookmark or replacing a folder cannot redirect a later stage of the run.
nonisolated struct ArchiveWorkspaceScope: Equatable, Sendable {
    @TaskLocal static var current: ArchiveWorkspaceScope?

    let configuration: ArchiveConfiguration
    let identity: ArchiveDirectoryIdentity

    init(_ configuration: ArchiveConfiguration) throws {
        let roots = configuration.folders.filter { $0.role != .excluded }
        guard roots.count == 1, let folder = roots.first, folder.role == .workspace,
              folder.bookmark?.isEmpty == false, folder.url.isFileURL, (folder.url.host ?? "").isEmpty,
              folder.url.path != "/", !folder.url.pathComponents.contains("..") else {
            throw ArchiveError("请在自动归档中重新选择并授权一个整理目录。")
        }
        self.configuration = configuration
        identity = try ArchiveDirectoryFileSystem.identity(folder.url)
    }

    func checkConfiguration(_ current: ArchiveConfiguration) throws {
        guard configuration == current else { throw ArchiveError("归档设置已更改，请重新选择。") }
    }

    func checkDirectory() throws {
        guard try ArchiveWorkspaceScope(configuration) == self else {
            throw ArchiveError("整理目录已更改，请重新选择。")
        }
    }
}

nonisolated struct ArchiveWorkspacePreview: Equatable, Sendable {
    var scanned = 0
    var newOrChanged = 0
    var unresolved = 0
    var partial = false
    var sampleNames: [String] = []
    // An in-memory comparison key for a second preview after user confirmation.
    // Include items outside the short list of names without keeping their paths.
    var metadataSignature = 0
}

extension ArchiveService {
    func workspaceScope(matching expected: ArchiveWorkspaceScope? = nil) throws -> ArchiveWorkspaceScope {
        let saved = state.configuration
        try expected?.checkConfiguration(saved)
        return try withAccess(saved) { config in
            try ArchiveFileSystem.validateConfiguration(config, stateDirectory: persistence.directory)
            return try ArchiveWorkspaceScope(saved)
        }
    }

    /// Read only directory entries and metadata. Preparing an AI context would read contents,
    /// store observations and change which files are considered stable on the next real run.
    func previewWorkspace(_ expected: ArchiveWorkspaceScope) throws -> ArchiveWorkspacePreview {
        try Task.checkCancellation()
        try expected.checkConfiguration(state.configuration)
        return try withAccess(state.configuration) { config in
            try expected.checkDirectory()
            try ArchiveFileSystem.validateConfiguration(config, stateDirectory: persistence.directory)
            let scan = try ArchiveFileSystem.scan(config, role: .inbox, hashing: false)
            var result = ArchiveWorkspacePreview(scanned: scan.files.count, partial: scan.warnings.contains { $0 != ArchiveFileSystem.exclusionNotice })
            var metadata = Hasher()
            let blocked = Set(state.operations.filter { [.planned, .undoPlanned, .needsReview].contains($0.status) }.map(\.source))
            let skipped = Dictionary(grouping: state.suggestions.filter { $0.status == .skipped }, by: \.source)
            let paths = Set(scan.files.map { $0.url.path })
            var relocated: [String: ArchiveFileRecord] = [:]
            for (path, record) in state.files ?? [:] where !paths.contains(path) {
                if config.excludesFile(URL(fileURLWithPath: path), size: record.size) { continue }
                relocated[record.fingerprint.identityKey] = record
            }
            for file in scan.files {
                try Task.checkCancellation()
                metadata.combine(file.url.path)
                metadata.combine(file.fingerprint.identityKey)
                guard !blocked.contains(file.url),
                      skipped[file.url]?.contains(where: { $0.fingerprint.sameMetadata(file.fingerprint) }) != true else { continue }
                let record = state.files?[file.url.path] ?? relocated.removeValue(forKey: file.fingerprint.identityKey)
                if let record, record.fingerprint.sameMetadata(file.fingerprint) {
                    if !record.isResolved { result.unresolved += 1 }
                } else {
                    result.newOrChanged += 1
                    if result.sampleNames.count < 5 { result.sampleNames.append(file.url.lastPathComponent) }
                }
            }
            result.metadataSignature = metadata.finalize()
            try expected.checkDirectory()
            return result
        }
    }
}
