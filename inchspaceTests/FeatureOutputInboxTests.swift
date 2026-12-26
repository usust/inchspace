import XCTest
@testable import inchspace

@MainActor
final class FeatureOutputInboxTests: XCTestCase {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "FeatureOutputInbox.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    func testPersistsOnlySafeTemplatesAndObjectReferences() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let taskID = UUID()
        let inbox = FeatureOutputInbox(defaults: defaults)
        let live = WorkspaceEntry(
            id: .task(taskID),
            title: "private-project-name",
            subtitle: "失败日志 /Users/private/path --token secret"
        )

        inbox.reconcileWorkspace([live])

        XCTAssertEqual(inbox.records.count, 1)
        XCTAssertEqual(inbox.records[0].target, .task(taskID))
        XCTAssertEqual(inbox.records[0].title, "命令任务需要处理")
        let encoded = try XCTUnwrap(defaults.data(forKey: "featureOutput.inbox.v1"))
        let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(text.contains("private-project-name"))
        XCTAssertFalse(text.contains("secret"))
        XCTAssertFalse(text.contains("/private/path"))

        let restored = FeatureOutputInbox(defaults: defaults)
        XCTAssertEqual(restored.workspaceEntries.map(\.id), [.task(taskID)])
        XCTAssertEqual(restored.workspaceEntries[0].title, "命令任务需要处理")
    }

    func testSourceResolutionClosesPersistedWorkWithoutDeletingHistory() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let syncID = UUID()
        let inbox = FeatureOutputInbox(defaults: defaults)
        let live = WorkspaceEntry(id: .sync(syncID), title: "ignored", subtitle: "ignored")
        let start = Date(timeIntervalSince1970: 1_000)

        inbox.reconcileWorkspace([live], now: start)
        inbox.reconcileWorkspace([], now: start.addingTimeInterval(5))

        XCTAssertTrue(inbox.workspaceEntries.isEmpty)
        XCTAssertEqual(inbox.records.count, 1)
        XCTAssertNotNil(inbox.records[0].resolvedAt)

        inbox.reconcileWorkspace([live], now: start.addingTimeInterval(10))
        XCTAssertEqual(inbox.records.filter(\.isOpen).count, 1)
        XCTAssertEqual(inbox.workspaceEntries.count, 1)
    }

    func testUnsupportedWorkspaceRowsAreNotPersisted() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = FeatureOutputInbox(defaults: defaults)

        inbox.reconcileWorkspace([
            WorkspaceEntry(id: .python(UUID()), title: "private", subtitle: "private"),
            WorkspaceEntry(id: .tool(.aiChat), title: "private", subtitle: "private")
        ])

        XCTAssertTrue(inbox.records.isEmpty)
    }

    func testModuleOnlyPromptDisclosesNoLocalObjectData() {
        let prompt = FeatureContextPrompt.initial(for: .projects)
        XCTAssertTrue(prompt.contains("项目工作区"))
        XCTAssertTrue(prompt.contains("不要猜测"))
        XCTAssertTrue(prompt.contains("受控上限"))
        XCTAssertFalse(prompt.contains("/Users/"))
    }

    func testDuplicateTargetsAreCoalescedAndReadStatePersists() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = FeatureOutputInbox(defaults: defaults)
        let target = WorkspaceEntry.Target.sync(UUID())
        let live = WorkspaceEntry(id: target, title: "ignored", subtitle: "ignored")

        inbox.reconcileWorkspace([live, live])

        XCTAssertEqual(inbox.records.count, 1)
        XCTAssertTrue(inbox.isUnread(target))
        inbox.markRead(target, at: Date(timeIntervalSince1970: 200))
        XCTAssertFalse(inbox.isUnread(target))

        let restored = FeatureOutputInbox(defaults: defaults)
        XCTAssertFalse(restored.isUnread(target))
        XCTAssertEqual(restored.records[0].readAt, Date(timeIntervalSince1970: 200))
    }

    func testExplicitResolutionClosesWorkAndCapacityBoundsPersistentRecords() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = FeatureOutputInbox(defaults: defaults)
        let live = (0..<105).map { _ in
            WorkspaceEntry(id: .task(UUID()), title: "ignored", subtitle: "ignored")
        }

        inbox.reconcileWorkspace(live, now: Date(timeIntervalSince1970: 300))

        XCTAssertEqual(inbox.records.count, 100)
        XCTAssertEqual(inbox.workspaceEntries.count, 100)
        let retained = try XCTUnwrap(inbox.records.first?.target)
        inbox.resolve(retained, at: Date(timeIntervalSince1970: 400))
        XCTAssertFalse(inbox.workspaceEntries.contains { $0.id == retained })
        XCTAssertFalse(inbox.containsOpen(retained))
        XCTAssertEqual(inbox.records.count, 100)
    }

    func testCorruptStoredDataFailsClosed() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not-json".utf8), forKey: "featureOutput.inbox.v1")

        XCTAssertTrue(FeatureOutputInbox(defaults: defaults).records.isEmpty)
    }
}
