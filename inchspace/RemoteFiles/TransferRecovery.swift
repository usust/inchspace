import Darwin
import Foundation

/// A saved connection can be renamed or have its credentials rotated. Neither change
/// should move a transfer to a different account, gateway or host key.
struct TransferRoute: Codable, Equatable {
    struct Endpoint: Codable, Equatable {
        let id: UUID
        let user: String
        let host: String
        let port: Int

        init(_ server: Server) {
            id = server.id
            user = server.user
            host = server.host
            port = server.port
        }
    }

    let target: Endpoint
    let gateway: Endpoint?
    let hostID: String

    init(server: Server, gateway: Server?, hostID: String) {
        target = Endpoint(server)
        self.gateway = gateway.map { Endpoint($0) }
        self.hostID = hostID
    }

    func savedServer(in servers: [Server]) -> Server? {
        guard let server = servers.first(where: { Endpoint($0) == target }), server.jumpHostID == gateway?.id else { return nil }
        if let gateway, !servers.contains(where: { Endpoint($0) == gateway && $0.jumpHostID == nil }) { return nil }
        return server
    }
}

struct TransferRecord: Codable, Equatable {
    enum Phase: String, Codable { case automatic, paused, publishing }

    let version: Int
    let id: UUID
    let createdAt: Date
    let route: TransferRoute
    let serverName: String
    var phase: Phase
    var plan: SFTPResumePlan.Snapshot
    var displayedBytes: Int64

    init(id: UUID, route: TransferRoute, serverName: String, plan: SFTPResumePlan.Snapshot) {
        version = 1
        self.id = id
        createdAt = Date()
        self.route = route
        self.serverName = serverName
        phase = .automatic
        self.plan = plan
        displayedBytes = plan.partialBytes
    }

    var uncertainResult: String {
        let stage = plan.stagingPath.map { "，并核对暂存位置 \($0)" } ?? ""
        return "无法确认替换是否完成。请先检查目标文件 \(plan.destination)\(stage)。此任务不会自动重试。"
    }

    func restoredRow() -> FileTransfer {
        let uncertain = phase == .publishing
        return FileTransfer(id: id, direction: plan.direction, source: plan.source.path, destination: plan.destination,
                            filename: plan.source.name, totalBytes: plan.source.size,
                            transferredBytes: displayedBytes, bytesPerSecond: 0, state: uncertain ? .failed : .paused,
                            error: uncertain ? uncertainResult : nil, serverName: serverName, isResumable: !uncertain,
                            hasPartialData: !uncertain && plan.stagingPath != nil, awaitingConnection: !uncertain)
    }
}

/// One atomic file per task isolates corrupt records and avoids rewriting a large queue
/// while a single transfer is running. Only metadata needed for that task is encoded.
struct TransferRecoveryStore {
    static let applicationDirectory = URL.applicationSupportDirectory
        .appending(path: "inchspace/RemoteFiles/Transfers", directoryHint: .isDirectory)
    let directory: URL

    private func url(for id: UUID) -> URL { directory.appending(component: id.uuidString + ".plist") }

    private func directoryExists() throws -> Bool {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw CocoaError(.fileReadNoPermission) }
        if info.st_mode & 0o777 != 0o700 {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        return true
    }

    func save(_ record: TransferRecord) throws {
        try record.plan.validate()
        if try !directoryExists() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let url = url(for: record.id)
        let data = try PropertyListEncoder().encode(record)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func remove(_ id: UUID) throws {
        guard try directoryExists() else { return }
        // Never recursively remove a directory that has replaced a record.
        if unlink(url(for: id).path) != 0, errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    func load() throws -> (records: [TransferRecord], invalid: Int) {
        guard try directoryExists() else { return ([], 0) }
        var records: [TransferRecord] = []
        var invalid = 0
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "plist" {
            do {
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      info.st_nlink == 1, info.st_size <= 512 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
                let record = try PropertyListDecoder().decode(TransferRecord.self, from: Data(contentsOf: file))
                guard record.version == 1, file.lastPathComponent == url(for: record.id).lastPathComponent,
                      record.route.hostID.count == 64, record.route.hostID.allSatisfy(\.isHexDigit),
                      record.displayedBytes >= 0, record.displayedBytes <= record.plan.source.size
                else { throw CocoaError(.fileReadCorruptFile) }
                try record.plan.validate()
                records.append(record)
            } catch { invalid += 1 }
        }
        return (records.sorted { $0.createdAt > $1.createdAt }, invalid)
    }
}
