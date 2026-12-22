import XCTest
@testable import inchspace

@MainActor
final class CodexChatServiceTests: XCTestCase {
    func testInstalledCodexListsAllPagesAndDeletesOnlyTheSelectedChat() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Supply only the temporary history location and executable search path.
        let environment = ["CODEX_HOME": root.path, "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        let service: CodexChatService
        do { service = try CodexChatService.installed(environment: environment) }
        catch CodexChatError.notInstalled { throw XCTSkip("本机未安装 Codex，跳过真实 CLI 集成测试。") }

        let ids = try (0..<101).map { try writeChat(to: root, archived: false, source: $0 == 0 ? "exec" : "cli") }
        let archivedID = try writeChat(to: root, archived: true)
        let chats = try await service.list()
        XCTAssertEqual(Set(chats.map(\.id)), Set(ids + [archivedID]))
        XCTAssertEqual(chats.filter(\.isArchived).map(\.id), [archivedID])
        XCTAssertEqual(Set(chats.map(\.title)), ["同名对话"])
        let directories = chats.map { URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath().path }
        XCTAssertEqual(Set(directories), [root.resolvingSymlinksInPath().path])
        XCTAssertEqual(chats.map(\.updatedAt), chats.map(\.updatedAt).sorted(by: >))

        try await service.delete(id: ids[0])
        let afterDelete = try await service.list()
        XCTAssertEqual(Set(afterDelete.map(\.id)), Set(ids.dropFirst() + [archivedID]))
        let batch = AppBatchOperation<UUID>()
        let selected = [archivedID, ids[1], ids[2]]
        let completed = expectation(description: "所选对话删除完成")
        batch.run(ids: selected + [ids[1]], title: "删除对话") { id in
            try await service.delete(id: id)
        } completion: { succeeded in
            XCTAssertEqual(succeeded, Set(selected))
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 20)
        let remaining = try await service.list()
        XCTAssertEqual(batch.finished, 3)
        XCTAssertEqual(Set(remaining.map(\.id)), Set(ids.dropFirst(3)))
    }

    private func fakeServer(in root: URL, replies: String) throws -> CodexChatService {
        let executable = root.appending(path: "codex")
        let script = """
        #!/bin/sh
        read -r initialize
        echo '{"id":1,"result":{}}'
        read -r initialized
        read -r request
        \(replies)
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return CodexChatService(executable: executable, environment: [:])
    }

    func testUnsupportedDeletionReturnsAnErrorDespiteInterleavedNotification() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try fakeServer(in: root, replies: #"""
        echo '{"method":"thread/status/changed","params":{}}'
        echo '{"id":2,"error":{"code":-32601,"message":"method not found"}}'
        """#)
        do {
            try await service.delete(id: UUID())
            XCTFail("删除失败时应向调用方报告错误")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("请更新 Codex"), error.localizedDescription)
        }
    }

    func testServerFailureReportsOnlyTheCodeAndRecoveryGuidance() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try fakeServer(in: root, replies: #"""
        echo '{"id":2,"error":{"code":-32000,"message":"private conversation /Users/example"}}'
        """#)
        do {
            _ = try await service.list()
            XCTFail("Expected a server failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("-32000"))
            XCTAssertTrue(error.localizedDescription.contains("刷新"))
            XCTAssertFalse(error.localizedDescription.contains("private"))
            XCTAssertFalse(error.localizedDescription.contains("/Users/"))
        }
    }

    func testRejectsOversizedResponseWithoutNewline() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try fakeServer(in: root, replies: """
        /bin/dd if=/dev/zero bs=1048576 count=4 2>/dev/null
        printf x
        """)
        do {
            try await service.delete(id: UUID())
            XCTFail("Expected a bounded response")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("单条响应过大"), error.localizedDescription)
        }
    }

    func testLongPreviewsAreAcceptedOnPaginatedLists() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let service = try fakeServer(in: root, replies: #"""
        printf '%s' '{"id":2,"result":{"data":[{"id":"\#(id)","preview":"'
        /bin/dd if=/dev/zero bs=1048576 count=4 2>/dev/null | /usr/bin/tr '\000' 'a'
        echo '","cwd":"/tmp","updatedAt":123}]}}'
        read -r archived
        echo '{"id":3,"result":{"data":[]}}'
        """#)
        let chats = try await service.list()
        XCTAssertEqual(chats.map(\.id), [id])
        XCTAssertEqual(chats.first?.preview.utf8.count, 4 * 1024 * 1024)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeChat(to root: URL, archived: Bool, source: String = "cli") throws -> UUID {
        let id = UUID()
        let directory = root.appending(path: archived ? "archived_sessions" : "sessions/2026/11/18")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "rollout-2026-11-18T11-21-00-\(id.uuidString.lowercased()).jsonl")
        let timestamp = "2026-11-18T11:21:00Z"
        let rows: [[String: Any]] = [
            ["timestamp": timestamp, "type": "session_meta", "payload": [
                "id": id.uuidString.lowercased(), "timestamp": timestamp, "cwd": root.path,
                "originator": "codex_cli_rs", "source": source, "cli_version": "0.150.0", "model_provider": "openai"
            ]],
            ["timestamp": timestamp, "type": "event_msg", "payload": ["type": "user_message", "message": "同名对话"]],
            ["timestamp": timestamp, "type": "response_item", "payload": [
                "type": "message", "role": "user", "content": [["type": "input_text", "text": "同名对话"]]
            ]]
        ]
        var rollout = Data()
        for row in rows {
            rollout.append(try JSONSerialization.data(withJSONObject: row))
            rollout.append(0x0A)
        }
        try rollout.write(to: file)
        return id
    }
}
