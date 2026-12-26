import Observation
import XCTest
@testable import inchspace

@MainActor
final class ProjectResourceUsageSourcesTests: XCTestCase {
    private typealias Snapshot = ProjectResourceUsage.Snapshot

    private struct EmptyKeys: TerminalAIKeyStore {
        func apiKey(account: String) throws -> String { "" }
        func saveAPIKey(_ key: String, account: String) throws { XCTFail() }
        func deleteAPIKey(account: String) throws { XCTFail() }
    }

    private struct Stores {
        let launchpad: LaunchpadRepository
        let runner: RunnerStore
        let sync: FileSyncStore
        let servers: ServerManager
        let python: PythonEnvironmentStore
        let chat: AIChatStore

        init(_ root: URL) {
            let tasks = RunnerPersistence(fileURL: root.appending(path: "tasks.json"))
            launchpad = LaunchpadRepository(persistence: .init(fileURL: root.appending(path: "shortcuts.json")))
            runner = RunnerStore(persistence: tasks)
            sync = FileSyncStore(fileURL: root.appending(path: "sync.json"))
            servers = ServerManager(persistence: .init(fileURL: root.appending(path: "servers.json"), legacyPersistence: tasks),
                                    runProbe: { _, _, _ in XCTFail(); throw CancellationError() })
            python = PythonEnvironmentStore(fileURL: root.appending(path: "python.json"))
            chat = AIChatStore(database: AIChatPersistence(fileURL: root.appending(path: "chat.sqlite"))) { _ in
                XCTFail(); throw CancellationError()
            }
        }

        func snapshot(_ projects: [WorkspaceProject]) -> Snapshot {
            Snapshot(projects: projects, launchpad: launchpad, runner: runner, sync: sync,
                     servers: servers, python: python, chat: chat)
        }
    }

    private func temporaryDirectory() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: "ResourceUsage-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testReadsLoadedNamesAndCachedAvailabilityOnlyEvenAfterBackingFilesDisappear() throws {
        let root = try temporaryDirectory()
        let id = UUID()
        let folder = LaunchItem(id: id, name: "资料", category: .directory,
                                target: .directory(path: root.appending(path: "private-folder").path),
                                isAvailable: false, bookmarkData: Data("private-bookmark".utf8))
        let website = LaunchItem(name: "private-host.invalid", category: .website,
                                 target: .website(url: "https://private-host.invalid/?private-token"))
        try LaunchpadPersistenceService(fileURL: root.appending(path: "shortcuts.json"))
            .save(.init(items: [folder, website]))
        let task = RunnerTask(id: id, name: "构建", command: "private-command", workingDirectoryPath: "/private-path",
                              launchMode: .temporary, environment: [.init(key: "KEY", value: "private-value")])
        try RunnerPersistence(fileURL: root.appending(path: "tasks.json")).save(.init(tasks: [task]))
        let sync = FileSyncTask(id: id, name: "备份", serverID: id, remotePath: "/private-remote", log: "同步失败：private-log")
        try JSONEncoder().encode([sync]).write(to: root.appending(path: "sync.json"))
        let server = Server(id: id, name: "主机", host: "private-host.invalid", user: "private-user", credentialID: UUID())
        try ServerPersistence(fileURL: root.appending(path: "servers.json")).save(.init(servers: [server]))
        let env = PythonEnvironment(id: id, name: "工具环境", path: root.appending(path: "private-env").path,
                                    workingDirectory: "/private-path")
        try JSONEncoder().encode([env]).write(to: root.appending(path: "python.json"))
        let stores = Stores(root)
        try FileManager.default.removeItem(at: root)

        let labels: [ProjectResourceUsage.Label] = [
            .init(id: .init(kind: .shortcut, objectID: id), title: "资料", relocate: true),
            .init(id: .init(kind: .shortcut, objectID: website.id), title: "网站收藏"),
            .init(id: .init(kind: .task, objectID: id), title: "构建"),
            .init(id: .init(kind: .sync, objectID: id), title: "备份"),
            .init(id: .init(kind: .server, objectID: id), title: "主机"),
            .init(id: .init(kind: .python, objectID: id), title: "工具环境")
        ]
        let projects = [WorkspaceProject(name: "项目", resources: labels.map(\.id))]
        let actual = stores.snapshot(projects)
        XCTAssertEqual(actual, Snapshot(projects: projects, labels: labels, unknown: []))
        XCTAssertFalse(String(reflecting: actual).contains("private-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testDamagedSourcesAreUnknownAndReadableEmptyLibrariesAreUnlisted() throws {
        let root = try temporaryDirectory()
        let refs = ProjectReference.Kind.allCases.map { ProjectReference(kind: $0, objectID: UUID()) }
        let projects = [WorkspaceProject(name: "项目", resources: refs)]
        let empty = Stores(root)
        XCTAssertEqual(empty.snapshot(projects), Snapshot(projects: projects, labels: [], unknown: [.conversation]))
        for name in ["tasks", "shortcuts", "servers", "sync", "python"] {
            try Data("[".utf8).write(to: root.appending(path: "\(name).json"))
        }
        let broken = Stores(root)
        XCTAssertEqual(broken.snapshot(projects), Snapshot(projects: projects, labels: [],
                                                          unknown: Set(ProjectReference.Kind.allCases)))
        XCTAssertNotEqual(empty.snapshot(projects), broken.snapshot(projects))
        XCTAssertEqual(empty.snapshot([]), broken.snapshot([]))
        XCTAssertNil(broken.chat.selected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "chat.sqlite").path))
    }

    func testHistoryReadAndLayoutSaveErrorsDoNotInvalidateReadableNames() throws {
        let root = try temporaryDirectory()
        let persistence = RunnerPersistence(fileURL: root.appending(path: "tasks.json"))
        let task = RunnerTask(name: "检查", command: "private-command", workingDirectoryPath: "/private-path",
                              launchMode: .temporary, environment: [])
        try persistence.save(.init(tasks: [task]))
        try Data("[".utf8).write(to: persistence.historyURL)
        let stores = Stores(root)
        XCTAssertTrue(stores.runner.historyUnreadable)
        let item = LaunchItem(name: "示例", category: .application,
                              target: .application(bundleIdentifier: "invalid.example.app", path: nil))
        try stores.launchpad.replaceConfiguration(.init(items: [item]))
        let saved = root.appending(path: "shortcuts.json")
        try FileManager.default.removeItem(at: saved)
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: false)
        stores.launchpad.saveImmediately()
        XCTAssertNotNil(stores.launchpad.persistenceError)
        let labels: [ProjectResourceUsage.Label] = [
            .init(id: .init(kind: .task, objectID: task.id), title: task.name),
            .init(id: .init(kind: .shortcut, objectID: item.id), title: item.name)
        ]
        let projects = [WorkspaceProject(name: "项目", resources: labels.map(\.id))]
        XCTAssertEqual(stores.snapshot(projects), Snapshot(projects: projects, labels: labels, unknown: []))
    }

    func testKeepsDuplicateSourceIDsForAmbiguityAndDoesNotPickAnArbitraryName() throws {
        let root = try temporaryDirectory()
        let id = UUID()
        let sync = FileSyncTask(id: id, name: "private-first", serverID: id)
        var duplicate = sync
        duplicate.name = "private-second"
        try JSONEncoder().encode([sync, duplicate]).write(to: root.appending(path: "sync.json"))
        let server = Server(id: id, name: "private-server", host: "private.invalid", user: "alice", credentialID: UUID())
        try ServerPersistence(fileURL: root.appending(path: "servers.json")).save(.init(servers: [server, server]))
        let a = ProjectReference(kind: .sync, objectID: id), b = ProjectReference(kind: .server, objectID: id)
        let projects = [WorkspaceProject(name: "项目", resources: [a, b])]
        let actual = Stores(root).snapshot(projects)
        let labels: [ProjectResourceUsage.Label] = [.init(id: a, title: sync.name), .init(id: a, title: duplicate.name),
                                                    .init(id: b, title: server.name), .init(id: b, title: server.name)]
        XCTAssertEqual(actual, Snapshot(projects: projects, labels: labels, unknown: []))
        XCTAssertNotEqual(actual, Snapshot(projects: projects, labels: [labels[0], labels[2]], unknown: []))
        XCTAssertFalse(String(reflecting: actual).contains("private-"))
    }

    func testUsesStableLaunchpadSnapshotAndIgnoresUnreferencedChanges() throws {
        let root = try temporaryDirectory()
        let item = LaunchItem(name: "应用", category: .application,
                              target: .application(bundleIdentifier: "invalid.example.fixture", path: nil))
        let ref = ProjectReference(kind: .shortcut, objectID: item.id)
        let projects = [WorkspaceProject(name: "项目", resources: [ref])]
        let stores = Stores(root)
        let library = stores.launchpad
        try library.replaceConfiguration(.init(items: [item]))
        let original = stores.snapshot(projects)
        library.beginInteractiveMutation()
        library.renameItem(id: item.id, to: "拖动中")
        XCTAssertEqual(stores.snapshot(projects), original)
        library.cancelInteractiveMutation()
        let other = LaunchItem(name: item.name, category: .application,
                               target: .application(bundleIdentifier: "invalid.example.other", path: nil))
        try library.replaceConfiguration(.init(items: [other, item]))
        XCTAssertEqual(stores.snapshot(projects), original)
        var unavailable = item
        unavailable.isAvailable = false
        try library.replaceConfiguration(.init(items: [unavailable]))
        XCTAssertNotEqual(stores.snapshot(projects), original)
    }

    func testBlankConversationsAreExcludedAndOnlyRenamedTitlesAreProjected() async throws {
        let root = try temporaryDirectory()
        let stores = Stores(root)
        let suite = "ResourceUsage.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let unrelated = [WorkspaceProject(name: "项目", resources: [.init(kind: .sync, objectID: UUID())])]
        _ = withObservationTracking { stores.snapshot(unrelated) } onChange: {
            XCTFail("An unrelated reference should not observe chat startup or selection")
        }
        await stores.chat.start(settings: TerminalAISettings(defaults: defaults, keyStore: EmptyKeys()))
        await stores.chat.flush()
        await stores.chat.database.close()
        let session = try XCTUnwrap(stores.chat.selected)
        let ref = ProjectReference(kind: .conversation, objectID: session.id)
        let projects = [WorkspaceProject(name: "项目", resources: [ref])]
        let blank = Snapshot(projects: projects, labels: [], unknown: [])
        XCTAssertEqual(stores.snapshot(projects), blank)
        session.info.title = "private-question"
        session.info.draft = "private-draft"
        session.info.preview = "private-preview"
        let anonymous = Snapshot(projects: projects, labels: [.init(id: ref, title: "AI 对话")], unknown: [])
        XCTAssertEqual(stores.snapshot(projects), anonymous)
        XCTAssertFalse(String(reflecting: stores.snapshot(projects)).contains("private-"))
        session.info.draft = ""
        XCTAssertEqual(stores.snapshot(projects), blank)
        session.info.isPinned = true
        session.info.updatedAt = .distantPast
        session.loadError = "private-read-error"
        stores.chat.notice = "private-export-error"
        XCTAssertEqual(stores.snapshot(projects), anonymous)
        session.info.isPinned = false
        session.info.title = "部署讨论"
        session.info.isRenamed = true
        XCTAssertEqual(stores.snapshot(projects), Snapshot(projects: projects,
                                                        labels: [.init(id: ref, title: "部署讨论")], unknown: []))
    }

    func testProjectLinkedConversationsReachSearchRecentsAndMenuWithoutUnlinkedChats() async throws {
        let root = try temporaryDirectory()
        let stores = Stores(root)
        let suite = "LinkedConversationSearch.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let projects = ProjectStore(url: root.appending(path: "projects.json"))
        await stores.chat.start(settings: TerminalAISettings(defaults: defaults, keyStore: EmptyKeys()))

        let linked = try XCTUnwrap(stores.chat.selected)
        stores.chat.rename(linked, to: "关联方案")
        stores.chat.newChat()
        let unlinked = try XCTUnwrap(stores.chat.selected)
        stores.chat.rename(unlinked, to: "未关联方案")

        let reference = ProjectReference(kind: .conversation, objectID: linked.id)
        try projects.save(WorkspaceProject(name: "服务端", resources: [reference]))
        try projects.save(WorkspaceProject(name: "移动端", resources: [reference]))
        let extras = projects.extras(python: stores.python, chat: stores.chat)
        let entries = extras.entries()
        let conversation = try XCTUnwrap(entries.first { $0.id == .conversation(linked.id) })
        XCTAssertEqual(conversation.title, "关联方案")
        XCTAssertEqual(conversation.subtitle, "AI 对话 · 项目“服务端”、“移动端”")
        XCTAssertFalse(entries.contains { $0.id == .conversation(unlinked.id) })
        XCTAssertFalse(entries.contains { $0.title == "未关联方案" })

        let sources = WorkspaceSources(runner: stores.runner, servers: stores.servers, sync: stores.sync,
                                       launchpad: stores.launchpad,
                                       remote: RemoteFileWorkspace(defaults: defaults,
                                                                   recoveryDirectory: root.appending(path: "remote")),
                                       chat: stores.chat, extras: extras)
        XCTAssertTrue(WorkspaceSearchKind.global.contains(.conversation))
        XCTAssertEqual(sources.search("关联方案", from: .overview).map(\.id), [.conversation(linked.id)])
        XCTAssertTrue(sources.search("未关联方案", from: .overview).isEmpty)
        let route = sources.route(to: .conversation(linked.id))
        XCTAssertEqual(route.destination, .aiChat)
        route.perform?()
        XCTAssertEqual(stores.chat.selected?.id, linked.id)

        var recent = WorkspaceRecentResources()
        recent.record(.conversation(linked.id))
        defaults.set(recent.rawValue, forKey: WorkspaceRecentResources.storageKey)
        XCTAssertEqual(recent.entries(in: sources).map(\.id), [.conversation(linked.id)])
        let menu = WorkspaceMenuSnapshot(sources, defaults: defaults)
        XCTAssertEqual(menu.recent.map(\.id), [.conversation(linked.id)])

        stores.chat.delete(linked)
        XCTAssertFalse(extras.isValid(.conversation(linked.id)))
        XCTAssertNil(extras.entries().first { $0.id == .conversation(linked.id) })
        XCTAssertTrue(sources.search("关联方案", from: .overview).isEmpty)
        XCTAssertTrue(recent.entries(in: sources).isEmpty)
        XCTAssertTrue(WorkspaceMenuSnapshot(sources, defaults: defaults).recent.isEmpty)
        await stores.chat.flush()
        await stores.chat.database.close()
    }
}
