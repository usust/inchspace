import Foundation
import Security
import LocalAuthentication

/// One opt-in grant for this application's own CLI profile. The master password is never part of it.
nonisolated struct BitwardenSavedSession: Codable, Sendable {
    let account: BitwardenAccount
    let key: String
}

nonisolated protocol BitwardenSessionStorage: Sendable {
    func load(_ id: UUID) async throws -> BitwardenSavedSession?
    func save(_ value: BitwardenSavedSession, id: UUID) async throws
    func remove(_ id: UUID) async throws
}

/// Serialize Keychain calls off the main actor. Request non-interactive access for automatic restores.
actor BitwardenSessionKeychain: BitwardenSessionStorage {
    private let service = (Bundle.main.bundleIdentifier ?? "vip.lylab.inchspace") + ".bitwarden.local-unlock"

    private func query(_ id: UUID) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: id.uuidString,
                kSecAttrSynchronizable as String: false,
                kSecUseAuthenticationContext as String: context]
    }

    func load(_ id: UUID) throws -> BitwardenSavedSession? {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = try? JSONDecoder().decode(BitwardenSavedSession.self, from: data) else {
            throw BitwardenError.keychain
        }
        return value
    }

    func save(_ value: BitwardenSavedSession, id: UUID) throws {
        var item = query(id)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = "寸空间 · Bitwarden 自动解锁"
        item[kSecValueData as String] = try JSONEncoder().encode(value)
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw BitwardenError.keychain }
    }

    func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw BitwardenError.keychain }
    }
}

/// Preferences contain a random lookup ID only. Remove it synchronously before revoking a grant,
/// even when the Keychain is temporarily unavailable or the app quits during cleanup.
@MainActor final class BitwardenSessionMemory {
    private static let preference = "bitwarden.localUnlockID"
    private static let retired = "bitwarden.retiredUnlockIDs"
    private let storage: any BitwardenSessionStorage
    private let defaults: UserDefaults
    private var revision = 0
    private var id: UUID? { defaults.string(forKey: Self.preference).flatMap(UUID.init(uuidString:)) }
    var enabled: Bool { id != nil }

    init(storage: (any BitwardenSessionStorage)? = nil, defaults: UserDefaults = .standard) {
        self.storage = storage ?? BitwardenSessionKeychain()
        self.defaults = defaults
        // An earlier process may have quit or the Keychain may have been locked during removal.
        for id in (defaults.stringArray(forKey: Self.retired) ?? []).compactMap(UUID.init(uuidString:)) where id != self.id {
            _ = remove(id)
        }
    }

    func load(for account: BitwardenAccount) async throws -> String? {
        guard let id else { return nil }
        let saved = try await storage.load(id)
        try Task.checkCancellation()
        guard id == self.id else { throw CancellationError() }
        guard let saved, saved.account == account else {
            try await forget()?.value
            return nil
        }
        return saved.key
    }

    func remember(_ key: String, for account: BitwardenAccount) async throws {
        let cleanup = forget()
        let current = revision
        try await cleanup?.value
        try Task.checkCancellation()
        guard current == revision else { throw CancellationError() }
        let id = UUID()
        try await storage.save(.init(account: account, key: key), id: id)
        if Task.isCancelled || current != revision {
            _ = remove(id)
            throw CancellationError()
        }
        defaults.set(id.uuidString, forKey: Self.preference)
    }

    @discardableResult func forget() -> Task<Void, Error>? {
        revision &+= 1
        guard let id else { return nil }
        defaults.removeObject(forKey: Self.preference)
        return remove(id)
    }

    private func remove(_ id: UUID) -> Task<Void, Error> {
        var retired = defaults.stringArray(forKey: Self.retired) ?? []
        if !retired.contains(id.uuidString) {
            retired.append(id.uuidString)
            defaults.set(retired, forKey: Self.retired)
        }
        return Task { [storage, defaults] in
            try await storage.remove(id)
            var remaining = defaults.stringArray(forKey: Self.retired) ?? []
            remaining.removeAll { $0 == id.uuidString }
            if remaining.isEmpty { defaults.removeObject(forKey: Self.retired) }
            else { defaults.set(remaining, forKey: Self.retired) }
        }
    }
}
