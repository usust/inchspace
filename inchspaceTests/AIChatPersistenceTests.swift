import SQLite3
import XCTest
@testable import inchspace

@MainActor
final class AIChatPersistenceTests: XCTestCase {
    func testLaunchRecoversOnlyInFlightReplyAndRestoresSelectionDraftAndModel() async throws {
        let file = temporaryDatabase()
        let store = AIChatPersistence(fileURL: file)
        let profile = TerminalAIProviderProfile.preset(.ollama, configuration: .init(
            service: .ollama, baseURL: TerminalAIService.ollama.defaultBaseURL, model: "local-a"
        ))
        var chat = AIChatConversation(title: "代码解释", model: AIChatModel(profile: profile), draft: "下一条草稿",
                                      isPinned: true, isGenerating: true, messageCount: 4)
        var turns = [
            AIChatMessage(sequence: 1, role: .user, content: "第一问"),
            AIChatMessage(sequence: 2, role: .assistant, content: "用户停止的回答", state: .stopped),
            AIChatMessage(sequence: 3, role: .user, content: "第二问"),
            AIChatMessage(sequence: 4, role: .assistant, content: "", model: "local-a", state: .generating)
        ]
        try await store.save(chat, messages: turns)
        try await store.select(chat.id)
        turns[3].content = "崩溃前已收到的部分内容"
        try await store.save(chat, messages: [turns[3]])

        chat.isGenerating = false
        turns[3].state = .interrupted
        for _ in 0..<2 {
            let relaunched = AIChatPersistence(fileURL: file)
            let restored = try await relaunched.restore()
            let replies = try await relaunched.messages(in: chat.id)
            XCTAssertEqual(restored.selectedID, chat.id)
            XCTAssertEqual(restored.conversations, [chat])
            XCTAssertEqual(replies, turns)
        }
    }

    func testPaginationAndRegenerationReplaceOnlyOnePositionAndExportAllPages() async throws {
        let store = AIChatPersistence(fileURL: temporaryDatabase())
        var chat = AIChatConversation(title: "长对话", draft: "未发送的草稿", messageCount: 126)
        var turns = (1...126).map { sequence in
            AIChatMessage(sequence: sequence, role: sequence.isMultiple(of: 2) ? .assistant : .user, content: "第\(sequence)条")
        }
        try await store.save(chat, messages: turns)
        chat.isPinned = true
        try await store.save(chat)
        turns[125] = AIChatMessage(sequence: 126, role: .assistant, content: "新的回答\n\n```swift\nlet x = 1\n```",
                                   model: "model-b", provider: "服务商乙", state: .failed, error: "服务错误详情")
        try await store.save(chat, messages: [turns[125]])

        let newest = try await store.messages(in: chat.id)
        let middle = try await store.messages(in: chat.id, before: newest.first?.sequence)
        let oldest = try await store.messages(in: chat.id, before: middle.first?.sequence)
        let empty = try await store.messages(in: chat.id, before: oldest.first?.sequence)
        XCTAssertEqual(newest.count, 50)
        XCTAssertEqual(middle.count, 50)
        XCTAssertEqual(oldest.count, 26)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(oldest + middle + newest, turns)

        let text = try await store.exportMarkdown(chat.id)
        XCTAssertTrue(text.hasPrefix("# 长对话\n\n## 用户\n\n第1条"))
        XCTAssertTrue(text.contains("## AI · 服务商乙 · model-b\n\n\(turns[125].content)"))
        XCTAssertTrue(text.contains("生成失败"))
        XCTAssertFalse(text.contains("服务错误详情"))
        XCTAssertFalse(text.contains(chat.draft))
        let oldMatches = try await store.search("第126条")
        XCTAssertTrue(oldMatches.isEmpty)
    }

    func testLiteralUnicodeSearchAndCascadingDeleteAreConversationScoped() async throws {
        let file = temporaryDatabase()
        let store = AIChatPersistence(fileURL: file)
        let first = AIChatConversation(title: "SwiftUI 布局", draft: "不搜索草稿", messageCount: 2)
        let second = AIChatConversation(title: "另一个对话")
        try await store.save(first, messages: [
            AIChatMessage(sequence: 1, role: .user, content: "代码 '100%_ok'\0隐藏"),
            AIChatMessage(sequence: 2, role: .assistant, content: "中文 Ответ")
        ])
        try await store.save(second)
        try await store.select(first.id)
        for term in ["swiftui 布局", "'100%_OK'", "\0隐藏", "文 отВЕТ"] {
            let hits = try await store.search(term)
            XCTAssertEqual(hits, [first.id], term)
        }
        let draftHits = try await store.search(first.draft)
        XCTAssertTrue(draftHits.isEmpty)
        try await store.delete(first.id)
        let relaunched = AIChatPersistence(fileURL: file)
        let restored = try await relaunched.restore()
        XCTAssertEqual(restored.conversations, [second])
        XCTAssertNil(restored.selectedID)
        // Reusing the ID proves there are no orphaned message or selection rows.
        try await relaunched.save(AIChatConversation(id: first.id))
        let deletedHits = try await relaunched.search("代码")
        XCTAssertTrue(deletedHits.isEmpty)
        try await relaunched.select(second.id)
        try await relaunched.select(nil)
        let unselected = try await relaunched.restore()
        XCTAssertNil(unselected.selectedID)
    }

    func testSearchTargetsOldPagesAndKeepsOriginalUnicodeAndLiteralMatches() async throws {
        let database = AIChatPersistence(fileURL: temporaryDatabase())
        let chat = AIChatConversation(title: "历史记录", messageCount: 140)
        let titleOnly = AIChatConversation(title: "项目 Ответ%_", isRenamed: true)
        let term = "ответ%_"
        var rows = (1...140).map { sequence in
            AIChatMessage(sequence: sequence, role: sequence.isMultiple(of: 2) ? .assistant : .user, content: "消息 \(sequence)")
        }
        rows[2].content = "👩🏻‍💻 Ответ%_\0空字符"
        rows[23].content = String(repeating: "行内标记 `x`\n", count: 4_000) + "Ответ%_ 最后一行 ОТВЕТ%_"
        try await database.save(chat, messages: rows)
        try await database.save(titleOnly)
        try await database.select(titleOnly.id)

        let results = try await database.searchHistory("  \(term)  ")
        XCTAssertEqual(results[titleOnly.id]?.sequences, [])
        let hit = try XCTUnwrap(results[chat.id])
        XCTAssertEqual(hit.sequences, [24, 3])
        let snippet = try await database.searchExcerpt(for: hit)
        XCTAssertEqual(snippet?.match, "Ответ%_")
        XCTAssertTrue(snippet?.before.hasPrefix("…") == true)
        XCTAssertFalse(snippet?.before.contains("\n") == true)
        var page = try await database.searchPage(for: hit, index: 0)
        XCTAssertEqual(page.lines.map(\.sequence), [22, 23, 24, 25, 26])
        let first = try XCTUnwrap(page.highlight)
        XCTAssertEqual((rows[23].content as NSString).substring(with: first), "Ответ%_")
        XCTAssertFalse(page.move(backwards: true))
        XCTAssertTrue(page.move(backwards: false))
        let last = try XCTUnwrap(page.highlight)
        XCTAssertEqual((rows[23].content as NSString).substring(with: last), "ОТВЕТ%_")
        XCTAssertFalse(page.move(backwards: false))
        XCTAssertTrue(page.move(backwards: true))
        XCTAssertEqual(page.highlight, first)
        let back = try await database.searchPage(for: hit, index: 0, backwards: true)
        XCTAssertEqual(back.highlight, last)
        let older = try await database.searchPage(for: hit, index: 1)
        XCTAssertEqual(older.sequence, 3)
        XCTAssertEqual(older.lines.map(\.sequence), [1, 2, 3, 4, 5])
        let unicode = try await database.searchHistory("\0空字符")
        XCTAssertEqual(unicode[chat.id]?.sequences, [3])
        let restored = try await database.restore()
        XCTAssertEqual(restored.selectedID, titleOnly.id)
        let latest = try await database.messages(in: chat.id)
        XCTAssertEqual(latest, Array(rows.suffix(50)))
    }

    func testSearchNeverIncludesDraftsLocalResultsOrToolDetailsAndRejectsObsoleteHits() async throws {
        let database = AIChatPersistence(fileURL: temporaryDatabase())
        let chat = AIChatConversation(title: "资料", draft: "private-draft", messageCount: 4)
        try await database.save(chat, messages: [
            AIChatMessage(sequence: 1, role: .user, content: "网站密码"),
            AIChatMessage(sequence: 2, role: .assistant, content: "private-local-placeholder",
                          toolRecords: [AIChatToolRecord(tool: .openBitwarden, state: .completed)]),
            AIChatMessage(sequence: 3, role: .user, content: "公开问题"),
            AIChatMessage(sequence: 4, role: .assistant, content: "旧回答", error: "private-error")
        ])
        let hidden = try await database.searchHistory("private")
        let legacy = try await database.search("private")
        let tools = try await database.searchHistory("open_bitwarden")
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertTrue(legacy.isEmpty)
        XCTAssertTrue(tools.isEmpty)
        let results = try await database.searchHistory("旧回答")
        let hit = try XCTUnwrap(results[chat.id])
        let page = try await database.searchPage(for: hit, index: 0)
        XCTAssertEqual(page.lines.map(\.text), ["网站密码", "公开问题", "旧回答"])
        try await database.save(chat, messages: [AIChatMessage(sequence: 4, role: .assistant, content: "新的回答")])
        do {
            _ = try await database.searchPage(for: hit, index: 0)
            XCTFail("已被重新生成替代的消息不应定位到其他文本")
        } catch AIChatError.historyUnavailable { }
    }

    func testFailedBatchRollsBackConversationAndMessageRowsTogether() async throws {
        let store = AIChatPersistence(fileURL: temporaryDatabase())
        let chat = AIChatConversation(title: "保留旧标题")
        try await store.save(chat)
        var changed = chat
        changed.messageCount = 3
        changed.title = "新标题"
        do {
            try await store.save(changed, messages: [
                AIChatMessage(sequence: 1, role: .user, content: "应回滚"),
                AIChatMessage(sequence: 3, role: .user, content: "缺失第二条")
            ])
            XCTFail("不应写入有缺口的记录")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("不完整"))
        }
        let restored = try await store.restore()
        let hits = try await store.search("应回滚")
        XCTAssertEqual(restored.conversations, [chat])
        XCTAssertTrue(hits.isEmpty)
    }

    func testCorruptionIsIsolatedAndCannotSilentlyShortenHistory() async throws {
        let file = temporaryDatabase()
        let store = AIChatPersistence(fileURL: file)
        let broken = AIChatConversation(title: "损坏的会话")
        let damaged = AIChatConversation(title: "损坏的消息", messageCount: 1)
        let valid = AIChatConversation(title: "正常会话")
        try await store.save(broken)
        try await store.save(damaged, messages: [AIChatMessage(sequence: 1, role: .user, content: "测试")])
        try await store.save(valid)
        try await store.select(broken.id)
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let sql = """
            UPDATE conversations SET data = X'FF' WHERE id = '\(broken.id.uuidString)';
            UPDATE messages SET data = X'FF' WHERE conversation_id = '\(damaged.id.uuidString)';
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let relaunched = AIChatPersistence(fileURL: file)
        let restored = try await relaunched.restore()
        let warning = await relaunched.recoveryWarning
        XCTAssertNotNil(warning)
        XCTAssertNil(restored.selectedID)
        XCTAssertEqual(Set(restored.conversations.map(\.id)), [valid.id, damaged.id])
        do {
            _ = try await relaunched.messages(in: damaged.id)
            XCTFail("损坏的消息必须报错，不能静默跳过")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("损坏"))
        }
    }

    private func temporaryDatabase() -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appending(path: "chat.sqlite")
    }
}
