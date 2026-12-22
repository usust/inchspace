import Foundation
import Security

enum RunnerServerCredentialStore {
    private static let service = "vip.lylab.inchspace.runner-server"

    private static func lookup(_ serverID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serverID.uuidString
        ]
    }

    static func savePassword(_ password: String, for serverID: UUID) throws {
        let query = lookup(serverID)
        // The macOS keychain treats a nil byte pointer as “leave unchanged”.
        // Keep a backing buffer even for an explicitly empty password.
        let data: CFData
        if password.isEmpty {
            guard let empty = CFDataCreateMutable(nil, 1) else { throw credentialError(errSecAllocate) }
            data = empty
        } else {
            data = Data(password.utf8) as CFData
        }
        let value = [kSecValueData as String: data]
        // A failed update must leave the previous password available.
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(value) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw credentialError(status) }
    }

    static func password(for serverID: UUID) throws -> String {
        guard let password = try storedPassword(for: serverID) else {
            throw RunnerError.processFailed("未找到该服务器的密码，请移除后重新添加服务器。")
        }
        return password
    }

    static func storedPassword(for serverID: UUID) throws -> String? {
        var query = lookup(serverID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw credentialError(status) }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw credentialError(errSecDecode)
        }
        return password
    }

    static func deletePassword(for serverID: UUID) {
        try? removePassword(for: serverID)
    }

    static func removePassword(for serverID: UUID) throws {
        let status = SecItemDelete(lookup(serverID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw credentialError(status) }
    }

    private static func credentialError(_ status: OSStatus) -> RunnerError {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "错误代码 \(status)"
        return .processFailed("无法访问 macOS 钥匙串：\(detail)")
    }
}
