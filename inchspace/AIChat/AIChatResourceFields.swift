import CryptoKit
import Foundation

/// Bind only fields owned by a live store. Resource names and version digests are
/// for local resolution and review, never part of the model's field catalog.
@MainActor
enum AIChatResourceFields {
    static func make(runner: RunnerStore, servers: ServerManager, python: PythonEnvironmentStore,
                     sync: FileSyncStore, archive: ArchiveViewModel, projects: ProjectStore,
                     repository: LaunchpadRepository) -> [AIConfigField] {
        var fields = runnerFields(runner)
        fields += syncFields(sync, servers: servers)
        fields += archiveFields(archive)
        fields += serverFields(servers)
        fields += projectFields(projects)
        fields += projectLinks(projects, runner: runner, servers: servers, python: python, sync: sync, repository: repository)
        fields += pythonFields(python)
        fields += launchpadFields(repository)
        return fields
    }

    static func fingerprint(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(value) else { throw AIChatToolError.unavailable }
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    static func validName(_ text: String) throws {
        guard (1...128).contains(text.count), text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              text.rangeOfCharacter(from: .controlCharacters) == nil else { throw AIChatToolError.invalidCall }
    }

    /// Business errors often contain paths, account details or filenames.
    private static func commit<T>(_ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        do { return try await body() }
        catch is CancellationError { throw CancellationError() }
        catch let error as AIChatToolError { throw error }
        catch { throw AIChatToolError.executionFailed }
    }

    @MainActor
    struct Records<Item: Identifiable & Encodable> where Item.ID == UUID {
        let list: () throws -> [Item]
        let name: KeyPath<Item, String>
        let detail: (Item) -> String
        var revision: (Item) throws -> String = { try fingerprint($0) }

        func all() throws -> [Item] {
            let values = try list()
            guard Set(values.map(\.id)).count == values.count else { throw AIChatToolError.unavailable }
            return values
        }

        func current(_ id: UUID) throws -> Item {
            guard let item = try all().first(where: { $0.id == id }) else { throw AIChatToolError.staleTarget }
            return item
        }

        func unique(named title: String) throws -> Item {
            let matches = try all().filter { $0[keyPath: name] == title }
            guard matches.count == 1, let item = matches.first else { throw AIChatToolError.staleTarget }
            return item
        }

        func targets() throws -> [AIConfigTarget] {
            try all().enumerated().map { index, item in
                AIConfigTarget(id: item.id, name: item[keyPath: name], detail: "第 \(index + 1) 项 · \(detail(item))",
                               version: try revision(item))
            }
        }

        func field(_ key: String, _ title: String, _ kind: AIConfigKind, reset: AIConfigValue? = nil,
                   risk: String? = nil, privateValue: Bool = false,
                   validate: @escaping (AIConfigValue) throws -> Void = { _ in },
                   riskForTarget: ((Item) -> String?)? = nil,
                   read: @escaping (Item) throws -> AIConfigValue,
                   write: @escaping (Item, AIConfigValue) async throws -> Void) -> AIConfigField {
            var field = AIConfigField(key, title, kind, reset: reset, risk: risk, privateValue: privateValue,
                                      validate: validate, targets: targets, read: { try read(current($0)) }, write: { value, id in
                guard kind.accepts(value) else { throw AIChatToolError.invalidCall }
                try validate(value)
                try await commit { try await write(current(id), value) }
            })
            if let riskForTarget {
                // A risk callback is deliberately best effort. A stale or missing
                // target keeps the conservative static risk until the engine has
                // resolved and revalidated the target locally.
                field.riskForTarget = { id in
                    guard let id, let item = try? current(id) else { return risk }
                    return riskForTarget(item)
                }
            }
            return field
        }

        func rename(_ key: String, _ title: String,
                    save: @escaping (Item, String) async throws -> Void) -> AIConfigField {
            field(key, title, .text(128), privateValue: true, validate: { value in
                guard case .string(let newName) = value else { throw AIChatToolError.invalidCall }
                try validName(newName)
            }, read: { .string($0[keyPath: name]) }, write: { item, value in
                guard case .string(let newName) = value else { throw AIChatToolError.invalidCall }
                try await save(item, newName)
            })
        }

        /// Only empty containers support creation/removal. A missing ID after
        /// deletion is a verifiable result here, never a reason to create a record.
        func existence(_ key: String, _ title: String, create: @escaping (String) throws -> UUID,
                       remove: @escaping (Item) throws -> Void) -> AIConfigField {
            AIConfigField(key, "\(title)（true 新建，false 删除空项）", .bool,
                          risk: "新建或移除空\(title)。删除后无法自动恢复。", targets: targets, create: { title in
                try validName(title)
                guard try !all().contains(where: { $0[keyPath: name].localizedCaseInsensitiveCompare(title) == .orderedSame })
                else { throw AIChatToolError.staleTarget }
                return try await commit { try create(title) }
            }, read: { id in .bool(try all().contains { $0.id == id }) }, write: { value, id in
                guard value == .bool(false) else { throw AIChatToolError.invalidCall }
                try await commit { try remove(current(id)) }
            })
        }
    }
}
