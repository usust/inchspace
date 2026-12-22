import Foundation
import SQLite3

/// The sidebar reads only conversation metadata. A streaming checkpoint changes at most
/// the conversation and the in-flight reply, in the same transaction.
actor AIChatPersistence {
    private let fileURL: URL?
    private var database: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private(set) var recoveryWarning: String?

    init(fileURL: URL? = nil) { self.fileURL = fileURL }

    isolated deinit { close() }

    func close() {
        if let database { sqlite3_close_v2(database) }
        database = nil
    }

    /// Called once on launch. No request from the previous process can still be running.
    func restore() throws -> (conversations: [AIChatConversation], selectedID: UUID?) {
        recoveryWarning = nil
        var restored: [AIChatConversation] = []
        var selectedID: UUID?
        var damaged = 0
        try run("SELECT id, data FROM conversations") { row in
            guard let item = try? decodeConversation(row) else {
                damaged += 1
                return
            }
            restored.append(item)
        }
        for index in restored.indices where restored[index].isGenerating {
            var item = restored[index]
            item.isGenerating = false
            do {
                var changes: [AIChatMessage] = []
                if var reply = try messages(in: item.id, limit: 1).last,
                   reply.role == .assistant, reply.state == .generating {
                    reply.state = .interrupted
                    reply.interruptTools()
                    changes.append(reply)
                }
                try save(item, messages: changes)
            } catch StorageError.corruptMessages {
                damaged += 1
            }
            restored[index] = item
        }
        try run("SELECT conversation_id FROM selection") { row in selectedID = uuid(row) }
        if !restored.contains(where: { $0.id == selectedID }) { selectedID = nil }
        if damaged > 0 {
            recoveryWarning = "有 \(damaged) 个对话无法完整恢复，原始数据已保留。"
        }
        restored.sort { $0.updatedAt > $1.updatedAt }
        return (restored, selectedID)
    }

    func save(_ conversation: AIChatConversation, messages: [AIChatMessage] = []) throws {
        let key = Parameter.text(conversation.id.uuidString)
        try run("BEGIN IMMEDIATE")
        do {
            // A stale draft or a lost write must never silently truncate the model's history.
            var last = 0
            try run("SELECT max(sequence) FROM messages WHERE conversation_id = ?", [key]) { row in
                last = Int(sqlite3_column_int64(row, 0))
            }
            try run("""
                INSERT INTO conversations (id, title_key, data) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET title_key = excluded.title_key, data = excluded.data
                """, [key, .text(searchKey(conversation.title)), .blob(try encoder.encode(conversation))])
            for message in messages.sorted(by: { $0.sequence < $1.sequence }) {
                guard message.sequence > 0, message.sequence - 1 <= last else { throw StorageError.corruptMessages }
                last = max(last, message.sequence)
                let contentKey = message.isLocalBitwardenReply ? "" : searchKey(message.content)
                try run("""
                    INSERT INTO messages (conversation_id, sequence, content_key, data) VALUES (?, ?, ?, ?)
                    ON CONFLICT(conversation_id, sequence) DO UPDATE SET content_key = excluded.content_key, data = excluded.data
                    """, [key, .integer(message.sequence), .text(contentKey), .blob(try encoder.encode(message))])
            }
            guard last == conversation.messageCount else { throw StorageError.corruptMessages }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func select(_ id: UUID?) throws {
        guard let id else { return try run("DELETE FROM selection") }
        try run("INSERT OR REPLACE INTO selection (slot, conversation_id) VALUES (1, ?)", [.text(id.uuidString)])
    }

    func delete(_ id: UUID) throws {
        // Foreign keys remove messages and the last-opened pointer atomically.
        try run("DELETE FROM conversations WHERE id = ?", [.text(id.uuidString)])
    }

    func messages(in id: UUID, before: Int? = nil, limit: Int = 50) throws -> [AIChatMessage] {
        guard limit > 0, (before ?? Int.max) > 1 else { return [] }
        let key = Parameter.text(id.uuidString)
        var count = 0
        try run("SELECT id, data FROM conversations WHERE id = ?", [key]) { row in
            count = try decodeConversation(row).messageCount
        }
        let end = min(count, (before ?? Int.max) - 1)
        let size = min(end, limit)
        guard size > 0 else { return [] }
        var page: [AIChatMessage] = []
        try run("""
            SELECT sequence, data FROM messages
            WHERE conversation_id = ? AND sequence > ? AND sequence <= ? ORDER BY sequence
            """, [key, .integer(end - size), .integer(end)]) { row in
                let message = try decodeMessage(row)
                guard message.sequence == end - size + page.count + 1 else { throw StorageError.corruptMessages }
                page.append(message)
            }
        guard page.count == size else { throw StorageError.corruptMessages }
        return page
    }

    /// SQLite's built-in lower() only folds ASCII. Pre-fold once on write and use a
    /// literal substring match so punctuation in code and Chinese queries work too.
    private func searchKey(_ text: String) -> String {
        text.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    func search(_ query: String) throws -> Set<UUID> {
        var ids: Set<UUID> = []
        try cancellableSearch("""
            SELECT id FROM conversations AS c
            WHERE instr(c.title_key, ?1) > 0 OR EXISTS (
                SELECT 1 FROM messages WHERE conversation_id = c.id AND instr(content_key, ?1) > 0
            )
            """, query: query) { row in
                if let id = uuid(row) { ids.insert(id) }
            }
        return ids
    }

    /// Reverse primary-key order puts each conversation's latest match first. Read only
    /// keys here. Visible rows request one excerpt and the reader loads a small window.
    func searchHistory(_ query: String) throws -> [UUID: AIChatSearchMatch] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [:] }
        var results: [UUID: AIChatSearchMatch] = [:]
        try cancellableSearch("SELECT id FROM conversations WHERE instr(title_key, ?1) > 0", query: term) { row in
            if let id = uuid(row) { results[id] = AIChatSearchMatch(id: id, query: term) }
        }
        try cancellableSearch("""
            SELECT conversation_id, sequence FROM messages WHERE instr(content_key, ?1) > 0
            ORDER BY conversation_id DESC, sequence DESC
            """, query: term) { row in
                guard let id = uuid(row) else { return }
                let sequence = Int(sqlite3_column_int64(row, 1))
                guard sequence > 0, sequence < Int.max - 2 else { throw StorageError.corruptMessages }
                results[id, default: AIChatSearchMatch(id: id, query: term)].sequences.append(sequence)
            }
        return results
    }

    private func cancellableSearch(_ sql: String, query: String, row: (OpaquePointer) throws -> Void) throws {
        try Task.checkCancellation()
        let db = try open()
        sqlite3_progress_handler(db, 1_000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        try run(sql, [.text(searchKey(query))], row: row)
    }

    func exportMarkdown(_ id: UUID) throws -> String {
        let key = Parameter.text(id.uuidString)
        var conversation: AIChatConversation?
        try run("SELECT id, data FROM conversations WHERE id = ?", [key]) { conversation = try decodeConversation($0) }
        guard let conversation else { throw StorageError.notFound }
        var document = "# \(conversation.title)\n"
        var count = 0
        try run("SELECT sequence, data FROM messages WHERE conversation_id = ? ORDER BY sequence", [key]) { row in
            try Task.checkCancellation()
            let message = try decodeMessage(row)
            count += 1
            guard message.sequence == count else { throw StorageError.corruptMessages }
            let author = message.role == .user ? "用户" : ["AI", message.provider, message.model]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            document += "\n## \(author)\n\n\(message.content)\n"
            switch message.state {
            case .complete: break
            case .interrupted, .generating: document += "\n> 回答未完成\n"
            case .stopped: document += "\n> 已停止生成\n"
            case .failed: document += "\n> 生成失败\n"
            }
        }
        guard count == conversation.messageCount else { throw StorageError.corruptMessages }
        return document
    }

    // MARK: - SQLite

    private func open() throws -> OpaquePointer {
        if let database { return database }
        let url = fileURL ?? URL.applicationSupportDirectory.appending(path: "vip.lylab.inchspace/AIChat/chat.sqlite")
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // NOFOLLOW checks every path component. Resolve directory aliases (including
        // macOS /var -> /private/var) without following a symlink at the database itself.
        let canonicalParent = try parent.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath ?? parent.path
        let path = URL(filePath: canonicalParent).appending(path: url.lastPathComponent).path
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw StorageError.database("无法打开本地数据库。")
        }
        sqlite3_busy_timeout(handle, 5_000)
        let setup = """
            PRAGMA foreign_keys = ON;
            PRAGMA secure_delete = ON;
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = FULL;
            CREATE TABLE IF NOT EXISTS conversations (
                id TEXT PRIMARY KEY NOT NULL, title_key TEXT NOT NULL, data BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS messages (
                conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                sequence INTEGER NOT NULL, content_key TEXT NOT NULL, data BLOB NOT NULL,
                PRIMARY KEY (conversation_id, sequence)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS selection (
                slot INTEGER PRIMARY KEY CHECK (slot = 1),
                conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE
            );
            """
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            guard sqlite3_exec(handle, setup, nil, nil, nil) == SQLITE_OK else { throw failure(handle) }
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
        database = handle
        return handle
    }

    private enum Parameter { case text(String), integer(Int), blob(Data) }

    private func run(_ sql: String, _ parameters: [Parameter] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        let db = try open()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure(db) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in parameters.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .integer(let number): result = sqlite3_bind_int64(statement, index, Int64(number))
            case .text(let text): result = sqlite3_bind_text64(statement, index, text, UInt64(text.utf8.count), transient, UInt8(SQLITE_UTF8))
            case .blob(let data):
                result = data.withUnsafeBytes { bytes in
                    sqlite3_bind_blob64(statement, index, bytes.baseAddress, UInt64(bytes.count), transient)
                }
            }
            guard result == SQLITE_OK else { throw failure(db) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row(statement)
            case SQLITE_DONE: return
            case SQLITE_INTERRUPT where Task.isCancelled: throw CancellationError()
            default: throw failure(db)
            }
        }
    }

    private func uuid(_ row: OpaquePointer) -> UUID? {
        guard let value = sqlite3_column_text(row, 0) else { return nil }
        return UUID(uuidString: String(cString: value))
    }

    private func data(_ row: OpaquePointer) -> Data {
        guard let bytes = sqlite3_column_blob(row, 1) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1)))
    }

    private func decodeConversation(_ row: OpaquePointer) throws -> AIChatConversation {
        guard let item = try? decoder.decode(AIChatConversation.self, from: data(row)),
              item.id == uuid(row), item.messageCount >= 0 else { throw StorageError.corruptMessages }
        return item
    }

    private func decodeMessage(_ row: OpaquePointer) throws -> AIChatMessage {
        guard let item = try? decoder.decode(AIChatMessage.self, from: data(row)),
              item.sequence == sqlite3_column_int64(row, 0) else { throw StorageError.corruptMessages }
        return item
    }

    private func failure(_ db: OpaquePointer) -> StorageError {
        .database(String(cString: sqlite3_errmsg(db)))
    }

    private nonisolated enum StorageError: LocalizedError {
        case database(String), corruptMessages, notFound

        var errorDescription: String? {
            switch self {
            case .database(let detail): "AI 对话数据库出错：\(detail)"
            case .corruptMessages: "对话记录损坏或不完整，已停止操作并保留原始数据。"
            case .notFound: "此对话不存在或已被删除。"
            }
        }
    }
}
