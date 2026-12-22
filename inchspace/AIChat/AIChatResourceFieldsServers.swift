import Foundation

extension AIChatResourceFields {
    static func serverFields(_ manager: ServerManager) -> [AIConfigField] {
        let tags = Names { manager.tags.map { ($0.id, $0.name) } }
        let groups = Records<ServerGroup>(list: {
            guard !manager.loadFailed else { throw AIChatToolError.unavailable }
            return manager.groups
        }, name: \.name, detail: { group in
            let count = manager.servers.filter { $0.groupID == group.id }.count
            let children = manager.groups.filter { $0.parentID == group.id }.count
            return "\(count) 台服务器 · \(children) 个子分组"
        }, revision: { group in
            try fingerprint(group) + fingerprint(manager.groups.filter { $0.parentID == group.id }.map(\.id))
                + fingerprint(manager.servers.filter { $0.groupID == group.id }.map(\.id))
        })
        let records = Records<Server>(list: {
            guard !manager.loadFailed else { throw AIChatToolError.unavailable }
            return manager.servers
        }, name: \.name, detail: { server in
            let group = manager.group(for: server)?.name ?? "未分组"
            return "\(group) · \(server.operatingSystem.title)"
        }, revision: { server in
            try fingerprint(server) + fingerprint(manager.groups) + fingerprint(manager.isFavorite(server)) + tags.version()
        })
        func save(_ server: Server, change: (inout Server) throws -> Void) throws {
            // Keep the credential reference exactly as stored. Passing nil avoids
            // reading, creating or overwriting a password in the Keychain.
            let matching = manager.credentials.filter { $0.id == server.credentialID }
            guard matching.count == 1, let credential = matching.first, credential.serverID == server.id
            else { throw AIChatToolError.unavailable }
            var draft = server
            try change(&draft)
            draft.updatedAt = Date()
            try manager.saveServer(draft, credential: credential, password: nil, adding: false)
        }
        return [
            records.rename("server.name", "服务器显示名称") { server, name in
                try save(server) { $0.name = name }
            },
            records.field("server.favorite", "服务器收藏", .bool, reset: .bool(false),
                          read: { .bool(manager.isFavorite($0)) }) { server, value in
                try manager.setFavorite(value == .bool(true), for: server)
            },
            records.field("server.tags", "服务器已有标签完整名单，英文逗号分隔", .text(1024), reset: .string(""),
                          privateValue: true, validate: { _ = try tags.ids($0) }, read: { try tags.value($0.tagIDs) }) { server, value in
                let ids = try tags.ids(value)
                try save(server) { $0.tagIDs = ids }
            },
            records.field("server.group", "服务器所属已有分组或未分组", .text(128), reset: .string("未分组"),
                          privateValue: true, validate: { value in
                guard case .string(let name) = value else { throw AIChatToolError.invalidCall }
                if name != "未分组" { _ = try groups.unique(named: name) }
            }, read: { server in
                guard let id = server.groupID else { return .string("未分组") }
                let group = try groups.current(id)
                guard group.name != "未分组", try groups.unique(named: group.name).id == id else { throw AIChatToolError.unavailable }
                return .string(group.name)
            }) { server, value in
                guard case .string(let name) = value else { throw AIChatToolError.invalidCall }
                let id = name == "未分组" ? nil : try groups.unique(named: name).id
                try save(server) { $0.groupID = id }
            },
            records.field("server.connectionTimeout", "服务器连接超时秒数", .int(1...120), reset: .int(8),
                          read: { .int($0.connectionTimeout) }) { server, value in
                guard case .int(let seconds) = value else { throw AIChatToolError.invalidCall }
                try save(server) { $0.connectionTimeout = seconds }
            },
            records.field("server.keepAliveInterval", "服务器 Keep Alive 秒数，0 关闭", .int(0...3600), reset: .int(60),
                          read: { .int($0.keepAliveInterval) }) { server, value in
                guard case .int(let seconds) = value else { throw AIChatToolError.invalidCall }
                try save(server) { $0.keepAliveInterval = seconds }
            },
            records.field("server.notes", "服务器单行备注", .text(512), reset: .string(""), privateValue: true,
                          read: { server in
                guard AIConfigKind.text(512).accepts(.string(server.notes)) else { throw AIChatToolError.unavailable }
                return .string(server.notes)
            }) { server, value in
                guard case .string(let text) = value else { throw AIChatToolError.invalidCall }
                try save(server) { $0.notes = text }
            },
            groups.rename("serverGroup.name", "服务器分组名称") { group, name in
                guard name != "未分组" else { throw AIChatToolError.invalidCall }
                try manager.saveGroupMetadata(group.id, name: name)
            },
            groups.existence("serverGroup.exists", "服务器分组", create: { name in
                guard name != "未分组" else { throw AIChatToolError.invalidCall }
                let id = UUID()
                try manager.saveGroupMetadata(id, name: name, creating: true)
                return id
            }, remove: { try manager.saveGroupMetadata($0.id, name: nil) }),
            AIConfigField("server.periodicChecks", "定期检查全部服务器状态", .bool, reset: .bool(false),
                          risk: "启用后每五分钟通过网络检测已保存的服务器，可能使用已有 SSH 凭据进行状态检查。",
                          read: { .bool(manager.periodicChecksEnabled) }, write: { value in
                guard case .bool(let enabled) = value else { throw AIChatToolError.invalidCall }
                try Task.checkCancellation()
                manager.periodicChecksEnabled = enabled
            })
        ]
    }
}
