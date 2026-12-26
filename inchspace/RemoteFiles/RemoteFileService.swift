import Foundation

@MainActor
final class RemoteFileService {
    private let controlSuffix: String
    private let jumpHost: SFTPJumpHost?
    private let transport: SFTPTransport
    private var connection: SFTPConnection?
    var server: Server? { connection?.verified == true ? connection?.server : nil }
    private(set) var verifiedTransferHostID: String?
    typealias BatchRunner = @MainActor (String, CancellableProcess?) async throws -> ProcessResult
    private let batchRunner: BatchRunner?

    init(controlSuffix: String = "", jumpHost: SFTPJumpHost? = nil, transport: SFTPTransport? = nil, batchRunner: BatchRunner? = nil) {
        self.controlSuffix = controlSuffix
        self.jumpHost = jumpHost
        self.transport = transport ?? .system
        self.batchRunner = batchRunner
    }

    nonisolated private static let listingPattern = try? NSRegularExpression(
        pattern: #"^([bcdlps-][rwxStTs-]{9}[+@.]?)\s+\S+\s+\S+\s+\S+\s+(\d+)\s+(\S+)\s+(\d{1,2})\s+(\S+)\s+(.+)$"#
    )
    nonisolated private static let recentListingDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy MMM d HH:mm"
        return formatter
    }()
    nonisolated private static let historicalListingDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "MMM d yyyy"
        return formatter
    }()

    func trust(_ request: PendingHostTrust) throws {
        try transport.trust(request)
    }

    func connect(server: Server, credential: SSHCredential?) async throws -> String {
        disconnect()
        try SFTPJumpHost.validate(jumpHost, for: server)
        let jump = try jumpHost.map {
            try SFTPConnection(server: $0.server, credential: $0.credential, controlSuffix: controlSuffix, transport: transport)
        }
        let login = try SFTPConnection(server: server, credential: credential, jump: jump, controlSuffix: controlSuffix, transport: transport)
        connection = login
        let result: ProcessResult
        do {
            try await login.prepare()
            guard connection === login else { throw CancellationError() }
            result = try await runSFTP("pwd\n")
            guard connection === login else { throw CancellationError() }
            guard result.status == 0 else { throw classify(result.output) }
            verifiedTransferHostID = login.verifiedTransferHostID
        } catch {
            if connection === login { disconnect() }
            throw error
        }
        return Self.workingDirectory(in: result.output) ?? "."
    }

    private static func workingDirectory(in output: String) -> String? {
        let prefix = "Remote working directory: "
        guard let line = output.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(prefix + "/") }) else { return nil }
        return String(line.dropFirst(prefix.count))
    }

    // Persist the server's absolute path. A relative path can point elsewhere after a
    // login directory change, and resolving '..' locally would mishandle remote symlinks.
    func resolvedDirectory(_ path: String) async throws -> String {
        if path == "/" || (path.hasPrefix("/") && !path.contains("//") && !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })) {
            return path
        }
        let result = try await runSFTP("cd \(quote(path))\npwd\n")
        guard result.status == 0 else { throw classify(result.output) }
        guard let resolved = Self.workingDirectory(in: result.output) else { throw RemoteFileError.invalidListing }
        return resolved
    }

    func disconnect() {
        _ = disconnectAndWait()
    }

    func cancelAuthentication() { connection?.cancelAuthentication() }

    /// Only use the exact SSH master authenticated by this SFTP login. A missing
    /// master must fail closed instead of reconnecting with another identity.
    func performRelayOperation(_ operation: MacRelayDeployment.Operation, after previous: MacRelayDeployment.Inspection?,
                               on target: Server, verifiedHostID: String) async throws -> MacRelayDeployment.Response {
        guard let login = connection, jumpHost == nil, server == target, verifiedTransferHostID == verifiedHostID else {
            throw MacRelayDeployment.stale
        }
        _ = try MacRelayDeployment.Login(server: target, credential: login.credential)
        let request = try await MacRelayDeployment.Invocation.prepare(operation, after: previous)
        try Task.checkCancellation()
        guard connection === login, login.verified, verifiedTransferHostID == verifiedHostID else { throw MacRelayDeployment.stale }
        let arguments = ["-T", "-F", "/dev/null", "-S", login.controlPath, "-o", "ControlMaster=no",
                         "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                         "-p", String(target.port), "\(target.user)@\(target.host)", request.command]
        let result = try await transport.run("/usr/bin/ssh", arguments, request.input, Self.sftpEnvironment, nil)
        try Task.checkCancellation()
        guard connection === login, login.verified else { throw MacRelayDeployment.stale }
        return try operation.response(result, after: previous)
    }

    @discardableResult
    func disconnectAndWait() -> Task<Void, Never>? {
        verifiedTransferHostID = nil
        guard let current = connection else { return nil }
        self.connection = nil
        return current.close()
    }

    /// Pull directory contents with rsync, using the same credentials and verified host key as SFTP.
    func synchronize(_ task: FileSyncTask, to destination: URL, cancellation: CancellableProcess) async throws -> String {
        let ssh = try syncSSHArguments()
        let result = try await OpenSSHProcess.run(
            executable: "/usr/bin/rsync",
            arguments: FileSyncTask.arguments(task, destination: destination.path, ssh: ssh),
            cancellation: cancellation
        )
        guard result.status == 0 else { throw RemoteFileError.processFailed(String(result.output.suffix(12000))) }
        // FileSyncStore counts the complete result before trimming the persistent log.
        return result.output
    }

    func previewChanges(_ task: FileSyncTask, to destination: URL) async throws -> FileSyncPreview {
        let arguments = FileSyncTask.arguments(task, destination: destination.path, ssh: try syncSSHArguments(), preview: true)
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/rsync", arguments: arguments)
        guard result.status == 0 else { throw RemoteFileError.processFailed(String(result.output.suffix(12000))) }
        return try await FileSyncPreview.parse(result.output, destination: destination)
    }

    func watch(_ task: FileSyncTask, session: FileSyncWatchSession) throws -> AsyncThrowingStream<FileSyncWatchEvent, Error> {
        guard let server, let realtime = task.realtime else { throw RemoteFileError.noServer }
        var arguments = Array(try syncSSHArguments().dropFirst())
        arguments += ["-T", "\(server.user)@\(server.host)",
                      "exec \(FileSyncTask.shellQuote(realtime.executable)) --connect-or-watch --path \(FileSyncTask.shellQuote(task.remotePath)) --debounce-ms \(realtime.debounceMilliseconds)"]
        return session.events(executable: "/usr/bin/ssh", arguments: arguments)
    }

    private func syncSSHArguments() throws -> [String] {
        guard let connection, let server, jumpHost == nil else { throw RemoteFileError.noServer }
        var ssh = ["/usr/bin/ssh", "-p", String(server.port),
                   "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                   "-o", "ConnectTimeout=\(max(1, server.connectionTimeout))",
                   "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                   "-o", OpenSSHProcess.configurationOption("UserKnownHostsFile", value: transport.knownHostsURL.path),
                   "-o", OpenSSHProcess.configurationOption("ControlPath", value: connection.controlPath)]
        if let credential = connection.credential, credential.authentication == .sshKey, !credential.keyPath.isEmpty {
            ssh += ["-i", credential.keyPath]
        }
        return ssh
    }

    func installWatcher(archive: URL, remoteDirectory: String, cancellation: CancellableProcess) async throws -> String {
        guard let server else { throw RemoteFileError.noServer }
        let archivePath = "/tmp/inchspace-watch-\(UUID().uuidString).tar.gz"
        try await upload(localPath: archive.path, remotePath: archivePath, cancellation: cancellation)
        let command = Self.watcherInstallCommand(archivePath: archivePath, remoteDirectory: remoteDirectory, user: server.user)
        let arguments = Array(try syncSSHArguments().dropFirst()) + ["-T", "\(server.user)@\(server.host)", command]
        let result = try await OpenSSHProcess.run(executable: "/usr/bin/ssh", arguments: arguments, cancellation: cancellation)
        guard result.status == 0 else {
            throw RemoteFileError.processFailed("安装失败。需要 Linux AMD64、systemd、rsync，以及 root 或免密 sudo 权限。\n" + String(result.output.suffix(10000)))
        }
        return String(result.output.suffix(10000))
    }

    static func watcherInstallCommand(archivePath: String, remoteDirectory: String, user: String) -> String {
        let q = FileSyncTask.shellQuote
        return """
        set -eu
        archive=\(q(archivePath))
        stage=$(mktemp -d /tmp/inchspace-watch-install.XXXXXX)
        trap 'rm -rf -- "$stage"; rm -f -- "$archive"' EXIT HUP INT TERM
        tar -xzf "$archive" -C "$stage"
        cd "$stage"
        sha256sum -c SHA256SUMS
        if [ "$(id -u)" = 0 ]; then
            sh ./install.sh --path \(q(remoteDirectory)) --user \(q(user))
        else
            sudo -n sh "$stage/install.sh" --path \(q(remoteDirectory)) --user \(q(user))
        fi
        """
    }

    func list(_ path: String, showsHiddenFiles: Bool, cancellation: CancellableProcess? = nil) async throws -> [FileItem] {
        // `cd` follows directory symlinks and also verifies that the target is
        // actually a readable directory before returning any listing rows.
        // Numeric IDs keep spaces in a user or group name out of the listing columns.
        try cancellation?.checkCancellation()
        let result = try await runSFTP("cd \(quote(path))\nls -lan .\n", cancellation: cancellation)
        try cancellation?.checkCancellation()
        guard result.status == 0 else { throw classify(result.output) }
        return try await Self.parseListing(result.output, parent: path, showsHiddenFiles: showsHiddenFiles)
    }

    @concurrent private static func parseListing(_ output: String, parent: String, showsHiddenFiles: Bool) async throws -> [FileItem] {
        var items = [FileItem]()
        var names = Set<String>()
        for line in output.split(separator: "\n") where !line.hasPrefix("sftp> ") {
            // A skipped or ambiguous entry could make a later replacement look like a new upload.
            guard let item = parseListingLine(String(line), parent: parent), !item.name.isEmpty,
                  names.insert(item.name).inserted else { throw RemoteFileError.invalidListing }
            if item.name == "." || item.name == ".." || (!showsHiddenFiles && item.name.hasPrefix(".")) { continue }
            items.append(item)
        }
        return items.sorted(by: FileItem.defaultOrder)
    }

    func createDirectory(named name: String, in path: String) async throws {
        try await checked("mkdir \(quote(join(path, name)))\n")
    }

    func rename(_ item: FileItem, to name: String) async throws {
        guard name != item.name else { return }
        let destination = join(parent(of: item.path), name)
        guard try await existingItem(at: destination) == nil else {
            throw RemoteFileError.processFailed("当前目录已有同名项目，请换一个名称。")
        }
        try await checked("rename \(quote(item.path)) \(quote(destination))\n")
    }

    func delete(_ items: [FileItem]) async throws {
        for item in items {
            try await removeRemoteItem(item)
        }
    }

    func remoteSize(_ path: String) async -> Int64 {
        guard let line = try? await runSFTP("ls -ln \(quote(path))\n").output.split(separator: "\n").last,
              let item = Self.parseListingLine(String(line), parent: parent(of: path)) else { return 0 }
        return item.size
    }

    func treeSize(_ item: FileItem) async -> Int64 {
        guard item.kind == .directory else { return item.size }
        guard !Task.isCancelled, let children = try? await list(item.path, showsHiddenFiles: true) else { return 0 }
        var total: Int64 = 0
        for child in children where child.kind != .symbolicLink {
            if Task.isCancelled { return total }
            let bytes = child.kind == .directory ? await treeSize(child) : child.size
            total += min(bytes, Int64.max - total)
        }
        return total
    }

    /// A successful upload may still need the user to remove an old backup.
    @discardableResult
    func upload(localPath: String, remotePath: String, uploadID: UUID = UUID(), replacing existing: FileItem? = nil,
                preservePermissions: Bool = false, shouldPublish: @MainActor () -> Bool = { true },
                verifyReplacement: (@MainActor () async throws -> Void)? = nil,
                cancellation: CancellableProcess) async throws -> String? {
        try Self.validateTransferPath(remotePath)
        let isDirectory = try URL(fileURLWithPath: localPath).resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        let temporary = stagingPath(for: remotePath, uploadID: uploadID)
        let command = try "put \(isDirectory ? "-r " : "")\(quote(localPath)) \(quote(temporary))\n"
        try cancellation.checkCancellation()
        do {
            let result = try await runSFTP(command, cancellation: cancellation)
            guard result.status == 0 else { throw classify(result.output) }
            try cancellation.checkCancellation()
            if preservePermissions, let existing, existing.kind == .file {
                let mode = try Self.permissionMode(existing.permissions)
                try await checked("chmod \(mode) \(quote(temporary))\n")
            }
            try await verifyReplacement?()
            return try await publishUpload(temporary, to: remotePath, replacing: existing, isDirectory: isDirectory,
                                           shouldPublish: shouldPublish, cancellation: cancellation)
        } catch {
            // A cancelled transfer must still be able to issue SFTP commands to remove its staging area.
            await Task { @MainActor in
                if let partial = try? await existingItem(at: temporary) { try? await removeRemoteItem(partial) }
            }.value
            throw error
        }
    }

    // Preserve just the nine rwx bits. Lowercase s/t include execute, uppercase S/T do not.
    private static func permissionMode(_ permissions: String?) throws -> String {
        guard let permissions, permissions.first == "-", permissions.count >= 10 else { throw RemoteFileError.invalidListing }
        let bits = permissions.dropFirst().prefix(9).reduce(0) { ($0 << 1) | ("rwxst".contains($1) ? 1 : 0) }
        return String(bits, radix: 8)
    }

    func publishUpload(_ temporary: String, to remotePath: String, replacing existing: FileItem?, isDirectory: Bool, expectedSize: Int64? = nil,
                       shouldPublish: @MainActor () -> Bool = { true }, cancellation: CancellableProcess) async throws -> String? {
        let publish = try "rename \(quote(temporary)) \(quote(remotePath))\n"
        // Read the staged file and the approved destination together, immediately before the rename.
        let items = try await list(parent(of: remotePath), showsHiddenFiles: true, cancellation: cancellation)
        guard items.first(where: { $0.name == (remotePath as NSString).lastPathComponent }) == existing else {
            throw RemoteFileError.destinationChanged
        }
        if let expectedSize {
            guard let staged = items.first(where: { $0.name == (temporary as NSString).lastPathComponent }),
                  staged.permissions?.first == "-", staged.size == expectedSize else { throw SFTPResumeError.incomplete }
        }
        guard shouldPublish() else { throw CancellationError() }
        try cancellation.beginPublishing()
        if let existing, existing.kind == .directory || isDirectory {
            return try await replaceRemoteFolderOrFile(existing, publish: publish)
        }
        try await checked(publish)
        return nil
    }

    func copyRegularFile(_ direction: TransferDirection, from source: String, to destination: String,
                         resuming: Bool, cancellation: CancellableProcess) async throws {
        try cancellation.checkCancellation()
        let verb = (resuming ? "re" : "") + (direction == .download ? "get" : "put")
        let result = try await runSFTP("\(verb) \(quote(source)) \(quote(destination))\n", cancellation: cancellation)
        try cancellation.checkCancellation()
        guard result.status == 0 else { throw classify(result.output) }
    }

    func removePartialUpload(at path: String) async throws {
        // Never recurse into a directory that may have replaced the temporary file.
        try await checked("rm \(quote(path))\n")
    }

    // POSIX rename cannot replace a nonempty directory. Keep the original alongside the
    // upload until the second rename succeeds, and never roll back over another writer.
    private func replaceRemoteFolderOrFile(_ existing: FileItem, publish: String) async throws -> String? {
        let backup = join(parent(of: existing.path), ".inchspace-backup-\(UUID().uuidString)")
        let move = try "rename \(quote(existing.path)) \(quote(backup))\n"
        do {
            try await checked(move + publish)
        } catch {
            do {
                if try await existingItem(at: backup) != nil {
                    guard try await existingItem(at: existing.path) == nil else { throw RemoteFileError.destinationChanged }
                    try await checked("rename \(quote(backup)) \(quote(existing.path))\n")
                }
            } catch {
                throw RemoteFileError.processFailed("未能确认替换结果，请检查目标和备份目录 \(backup)。")
            }
            throw error
        }
        do {
            if let old = try await existingItem(at: backup) { try await removeRemoteItem(old) }
            return nil
        } catch {
            return "已上传，但原项目备份未清理完毕，请检查 \(backup)。"
        }
    }

    func stagingPath(for remotePath: String, uploadID: UUID) -> String {
        join(parent(of: remotePath), ".inchspace-transfer-\(uploadID.uuidString)")
    }

    @concurrent func download(remotePath: String, to target: LocalDownload, isDirectory: Bool, replacing existing: FileItem? = nil,
                              cancellation: CancellableProcess) async throws {
        let command = try "get \(isDirectory ? "-r " : "")\(quote(remotePath)) \(quote(target.payload.path))\n"
        try cancellation.checkCancellation()
        try target.createStagingDirectory()
        defer { try? FileManager.default.removeItem(at: target.directory) }
        let result = try await runSFTP(command, cancellation: cancellation)
        try cancellation.checkCancellation()
        guard result.status == 0 else { throw classify(result.output) }
        try await cancellation.beginPublishing()
        try target.publish(replacing: existing)
    }

    private func checked(_ command: String) async throws {
        let result = try await runSFTP(command)
        guard result.status == 0 else { throw classify(result.output) }
    }

    func existingItem(at path: String, cancellation: CancellableProcess? = nil) async throws -> FileItem? {
        // OpenSSH SFTP lists a directory's children and has no `ls -d` option.
        let name = (path as NSString).lastPathComponent
        return try await list(parent(of: path), showsHiddenFiles: true, cancellation: cancellation).first { $0.name == name }
    }

    private func removeRemoteItem(_ item: FileItem) async throws {
        if item.kind == .directory {
            for child in try await list(item.path, showsHiddenFiles: true) {
                try await removeRemoteItem(child)
            }
            try await checked("rmdir \(quote(item.path))\n")
        } else {
            try await checked("rm \(quote(item.path))\n")
        }
    }

    static var sftpEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // OpenSSH octal-escapes Unicode names in the C locale. Keep listing dates in English as well.
        environment["LC_ALL"] = "en_US.UTF-8"
        return environment
    }

    private func runSFTP(_ commands: String, cancellation: CancellableProcess? = nil) async throws -> ProcessResult {
        if let batchRunner { return try await batchRunner(commands, cancellation) }
        guard let connection else { throw RemoteFileError.noServer }
        return try await connection.run(commands, cancellation: cancellation)
    }

    nonisolated private func classify(_ output: String) -> RemoteFileError {
        Self.connectionError(output)
    }

    nonisolated static func connectionError(_ output: String) -> RemoteFileError {
        let value = output.lowercased()
        if value.contains("permission denied") { return value.contains("publickey") || value.contains("password") ? .authenticationFailed : .permissionDenied }
        if value.contains("timed out") || value.contains("timeout") { return .timeout }
        if value.contains("host key verification failed") { return .processFailed("Host Key 校验失败，服务器身份可能已改变。") }
        if value.contains("connection refused") { return .processFailed("服务器拒绝连接。") }
        let line = output.split(separator: "\n").last(where: { !$0.isEmpty }).map(String.init) ?? "SFTP 操作失败。"
        return .processFailed(line)
    }

    nonisolated static func parseListingLine(_ line: String, parent: String) -> FileItem? {
        // OpenSSH SFTP may print `?` instead of a numeric hard-link count.
        // Capture the date fields as well so the table can display them.
        guard let listingPattern,
              let match = listingPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges == 7,
              let p = Range(match.range(at: 1), in: line),
              let s = Range(match.range(at: 2), in: line),
              let month = Range(match.range(at: 3), in: line),
              let day = Range(match.range(at: 4), in: line),
              let timeOrYear = Range(match.range(at: 5), in: line),
              let n = Range(match.range(at: 6), in: line) else { return nil }
        let permissions = String(line[p])
        let size = Int64(line[s]) ?? 0
        var name = String(line[n])
        let kind: FileItemKind = permissions.first == "d" ? .directory : (permissions.first == "l" ? .symbolicLink : .file)
        var target: String?
        // OpenSSH's numeric `ls -lan .` returns the literal link name, including any arrow in it.
        if kind == .symbolicLink, !name.hasPrefix("./"), let range = name.range(of: " -> ") {
            target = String(name[range.upperBound...]); name = String(name[..<range.lowerBound])
        }
        // `ls -l <directory>` commonly prefixes every result with that path.
        // A remote filename itself cannot contain '/', so retain only the last
        // component before joining it with the requested parent.
        if let slash = name.lastIndex(of: "/") {
            name = String(name[name.index(after: slash)...])
        }
        let path = parent == "/"
            ? "/\(name)"
            : "\(parent.hasSuffix("/") ? String(parent.dropLast()) : parent)/\(name)"
        return FileItem(
            name: name,
            path: path,
            kind: kind,
            size: size,
            modifiedAt: parseListingDate(
                month: String(line[month]),
                day: String(line[day]),
                timeOrYear: String(line[timeOrYear])
            ),
            permissions: permissions,
            linkTarget: target
        )
    }

    nonisolated private static func parseListingDate(month: String, day: String, timeOrYear: String) -> Date? {
        if timeOrYear.contains(":") {
            let calendar = Calendar.current
            let year = calendar.component(.year, from: Date())
            guard var date = recentListingDateFormatter.date(from: "\(year) \(month) \(day) \(timeOrYear)") else { return nil }
            // `ls` uses a time instead of a year for recent entries. Around New
            // Year, an entry from December can otherwise appear in the future.
            if date.timeIntervalSinceNow > 86_400,
               let previousYear = calendar.date(byAdding: .year, value: -1, to: date) {
                date = previousYear
            }
            return date
        }
        return historicalListingDateFormatter.date(from: "\(month) \(day) \(timeOrYear)")
    }

    nonisolated static func validateTransferPath(_ value: String) throws {
        guard !value.isEmpty, !value.utf8.contains(0), !value.contains(where: \.isNewline) else { throw RemoteFileError.invalidPath }
    }

    nonisolated private func quote(_ value: String) throws -> String {
        try Self.validateTransferPath(value)
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    private func join(_ parent: String, _ child: String) -> String { parent == "/" ? "/\(child)" : "\(parent.hasSuffix("/") ? String(parent.dropLast()) : parent)/\(child)" }
    private func parent(of path: String) -> String { (path as NSString).deletingLastPathComponent.isEmpty ? "/" : (path as NSString).deletingLastPathComponent }
}
