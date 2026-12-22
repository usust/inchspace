import Foundation

struct ServerPersistence {
    let fileURL: URL
    let legacyPersistence: RunnerPersistence

    nonisolated init(fileURL: URL? = nil, legacyPersistence: RunnerPersistence = RunnerPersistence()) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.fileURL = fileURL ?? base
            .appendingPathComponent("vip.lylab.inchspace", isDirectory: true)
            .appendingPathComponent("server-manager.json")
        self.legacyPersistence = legacyPersistence
    }

    func loadOrMigrate() throws -> ServerLibrary {
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(ServerLibrary.self, from: Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            // Only a missing library permits migration from Runner.
        }

        let legacy = try legacyPersistence.load()
        guard !legacy.servers.isEmpty else { return ServerLibrary() }
        let migrated = migrate(legacy.servers)
        try save(migrated)
        return migrated
    }

    func save(_ library: ServerLibrary) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.writeAtomically(encoder.encode(library), to: fileURL)
    }

    private func migrate(_ legacyServers: [RunnerServer]) -> ServerLibrary {
        var credentials: [SSHCredential] = []
        let servers = legacyServers.map { legacy in
            let credential = SSHCredential(
                id: legacy.id,
                serverID: legacy.id,
                authentication: legacy.authentication == .password ? .password : .sshKey,
                keyPath: legacy.keyPath,
                keyBookmark: legacy.keyBookmark
            )
            credentials.append(credential)
            return Server(
                id: legacy.id,
                name: legacy.name,
                host: legacy.host,
                user: legacy.username,
                port: legacy.port,
                credentialID: credential.id
            )
        }
        return ServerLibrary(servers: servers, credentials: credentials)
    }
}

struct SSHCredentialStore {
    var storedPassword: @MainActor (UUID) throws -> String? = { try RunnerServerCredentialStore.storedPassword(for: $0) }
    var savePassword: @MainActor (String, UUID) throws -> Void = { try RunnerServerCredentialStore.savePassword($0, for: $1) }
    var deletePassword: @MainActor (UUID) throws -> Void = { try RunnerServerCredentialStore.removePassword(for: $0) }
}
