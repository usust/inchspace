import Darwin
import Foundation
import XCTest
@testable import inchspace

@MainActor
final class AIChatResourceFieldsTests: XCTestCase {
    private let root: URL = {
        // The archive directory validator intentionally rejects the /var symlink.
        guard let path = realpath(URL.temporaryDirectory.path, nil) else { preconditionFailure("临时目录不可用") }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }()
    private var runnerFile: RunnerPersistence { RunnerPersistence(fileURL: root.appending(path: "runner.json")) }
    private var serverFile: ServerPersistence { ServerPersistence(fileURL: root.appending(path: "server.json"), legacyPersistence: runnerFile) }
    private var syncFile: URL { root.appending(path: "sync.json") }
    private let suite = "AIChatResourceFields.\(UUID())"

    private func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { [root, suite] in
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func field(_ key: String, in fields: [AIConfigField]) throws -> AIConfigField {
        try XCTUnwrap(fields.first(where: { $0.key == key }), key)
    }

    private func update(_ key: String, _ value: AIConfigValue, id: UUID, in fields: [AIConfigField]) async throws {
        let setting = try field(key, in: fields)
        try setting.validate(value)
        try await setting.write(value, id)
        XCTAssertEqual(try setting.read(id), value)
    }

    private func rejected(_ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("应拒绝执行", file: file, line: line) }
        catch is AIChatToolError {}
        catch { XCTFail("不应向对话传播业务错误：\(error)", file: file, line: line) }
    }

    private func manager() -> ServerManager {
        let credentials = SSHCredentialStore(storedPassword: { _ in XCTFail("不应读取凭据"); return nil },
                                             savePassword: { _, _ in XCTFail("不应保存凭据") },
                                             deletePassword: { _ in XCTFail("不应删除凭据") })
        return ServerManager(persistence: serverFile, credentialStore: credentials)
    }

    func testRunnerRenameDoesNotChangeLaunchRecipeAndInvalidatesOldTargets() async throws {
        try prepare()
        let first = RunnerTask(name: "构建", command: "private-command", workingDirectoryPath: "/private-root",
                               launchMode: .login, environment: [.init(key: "TOKEN", value: "private-token")])
        var second = first
        second.id = UUID()
        try runnerFile.save(.init(tasks: [first, second]))
        let store = RunnerStore(persistence: runnerFile)
        let fields = AIChatResourceFields.runnerFields(store)
        let name = try field("runner.name", in: fields)
        let targets = try XCTUnwrap(name.targets)
        let before = try targets()
        XCTAssertEqual(before.map(\.name), ["构建", "构建"])
        XCTAssertNotEqual(before[0].detail, before[1].detail)
        XCTAssertFalse(String(describing: before).contains("private"))
        XCTAssertTrue(name.privateValue)
        XCTAssertNil(name.risk)
        XCTAssertThrowsError(try name.validate(.string("  ")))
        XCTAssertThrowsError(try name.validate(.string("换\n行")))
        try await update("runner.name", .string("开发构建"), id: second.id, in: fields)
        XCTAssertEqual(try targets().first, before.first)
        XCTAssertNotEqual(try targets().last?.version, before.last?.version)
        try await update("runner.favorite", .bool(true), id: second.id, in: fields)
        try await update("runner.port", .int(8080), id: second.id, in: fields)
        let values = try runnerFile.load().tasks
        XCTAssertEqual(values.first?.name, first.name)
        let edited = try XCTUnwrap(values.last)
        XCTAssertEqual(edited.name, "开发构建")
        XCTAssertTrue(edited.isFavorite)
        XCTAssertEqual(edited.command, second.command)
        XCTAssertEqual(edited.environment, second.environment)
        XCTAssertEqual(edited.launchMode, .login)
        XCTAssertEqual(edited.port, 8080)
        XCTAssertEqual(store.snapshots[second.id]?.state, .stopped)
        XCTAssertNil(store.snapshots[second.id]?.pid)
        await rejected { try await name.write(.string("其他"), UUID()) }
        let mode = try field("runner.launchMode", in: fields)
        XCTAssertNotNil(mode.risk)
        XCTAssertThrowsError(try mode.validate(.string("login")))
        try await update("runner.launchMode", .string("background"), id: second.id, in: fields)
        try await update("runner.retainOutput", .bool(true), id: second.id, in: fields)
        XCTAssertTrue(store.history.retaining.contains(second.id))
        try await update("runner.retainOutput", .bool(false), id: second.id, in: fields)
        XCTAssertEqual(store.snapshots[second.id]?.state, .stopped)
    }

    func testRunnerGroupPreservesMembershipAndRejectsFailedSave() async throws {
        try prepare()
        let task = RunnerTask(name: "任务", command: "private-command", workingDirectoryPath: root.path, launchMode: .temporary, environment: [])
        let store = RunnerStore(persistence: runnerFile)
        try store.saveTask(task, editing: false)
        let fields = AIChatResourceFields.runnerFields(store)
        let exists = try field("runnerGroup.exists", in: fields)
        let create = try XCTUnwrap(exists.create)
        let group = try await create("开发")
        XCTAssertNotNil(exists.risk)
        await rejected { _ = try await create("开发") }
        try await update("runner.group", .string("开发"), id: task.id, in: fields)
        try await update("runnerGroup.name", .string("构建任务"), id: group, in: fields)
        await rejected { try await exists.write(.bool(false), group) }
        XCTAssertEqual(try runnerFile.load().tasks.first?.groupID, group)
        try await update("runner.group", .string("未分组"), id: task.id, in: fields)
        try await update("runnerGroup.exists", .bool(false), id: group, in: fields)
        XCTAssertTrue(try runnerFile.load().taskGroups.isEmpty)
        try FileManager.default.removeItem(at: runnerFile.fileURL)
        try FileManager.default.createDirectory(at: runnerFile.fileURL, withIntermediateDirectories: false)
        await rejected { try await self.field("runner.name", in: fields).write(.string("无法保存"), task.id) }
        XCTAssertEqual(store.tasks.first?.name, "任务")
    }

    func testSyncPlanAndHistoryPreserveApprovalAndNeverLaunchTransport() async throws {
        try prepare()
        let servers = manager()
        let server = Server(name: "存储", host: "private.invalid", user: "private-user", credentialID: UUID())
        try servers.saveServer(server, credential: .init(id: server.credentialID, serverID: server.id, authentication: .agent),
                               password: nil, adding: true)
        let local = root.appending(path: "local", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let task = FileSyncTask(name: "文档备份", serverID: server.id, remotePath: "/private-remote", localPath: local.path,
                                localBookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: local),
                                enabled: true, lastAttempt: Date(), log: "private-log")
        let target = try await FileSyncTransferTarget.prepare(server: server, task: task)
        let store = FileSyncStore(fileURL: syncFile, transport: { _ in XCTFail("配置更新不应启动传输"); return RemoteFileService() })
        XCTAssertTrue(store.save(task, approved: target))
        store.start(manager: servers)
        let fields = AIChatResourceFields.syncFields(store, servers: servers)
        let interval = try field("sync.intervalSeconds", in: fields)
        XCTAssertNotNil(interval.risk)
        XCTAssertFalse(String(describing: try interval.targets?()).contains("private"))
        XCTAssertThrowsError(try interval.validate(.int(61)))
        try await update("sync.name", .string("文件备份"), id: task.id, in: fields)
        try await update("sync.intervalSeconds", .int(900), id: task.id, in: fields)
        XCTAssertFalse(fields.contains { $0.key == "sync.enabled" })
        for key in ["sync.intervalSeconds", "sync.mode", "sync.debounceMilliseconds", "sync.historyPolicy"] {
            XCTAssertNotNil(try field(key, in: fields).risk(for: task.id))
        }
        try await update("sync.historyPolicy", .string("30,20,5000"), id: task.id, in: fields)
        try await update("sync.historyDays", .int(60), id: task.id, in: fields)
        try await update("sync.historyVersions", .int(50), id: task.id, in: fields)
        try await update("sync.historyMB", .int(10000), id: task.id, in: fields)
        await rejected { try await self.field("sync.mode", in: fields).write(.string("realtime"), task.id) }
        XCTAssertThrowsError(try field("sync.historyPolicy", in: fields).validate(.string("30,20,1")))
        let saved = try XCTUnwrap(FileSyncStore(fileURL: syncFile).tasks.first)
        XCTAssertEqual(saved.historyPolicy, .init(days: 60, versions: 50, bytes: 10_000_000_000))
        XCTAssertEqual(saved.interval, 900)
        XCTAssertEqual(saved.log, task.log)
        XCTAssertTrue(saved.enabled)
        XCTAssertTrue(store.running.isEmpty)
        let current = try XCTUnwrap(saved.approvedTarget)
        XCTAssertNotEqual(current, target)
        try current.validate(task: saved, server: server)
        try FileManager.default.moveItem(at: local, to: root.appending(path: "previous"))
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        await rejected { try await interval.write(.int(60), task.id) }
        XCTAssertEqual(store.tasks.first, saved)
        _ = await store.prepareForTermination()
    }

    func testPausedSyncSettingsDoNotStartOrRedirectWatcher() async throws {
        try prepare()
        let store = FileSyncStore(fileURL: syncFile)
        let task = FileSyncTask(name: "备份", serverID: UUID(), remotePath: "/remote", localPath: root.appending(path: "local").path,
                                localBookmark: Data([1]), enabled: false)
        XCTAssertTrue(store.save(task))
        let fields = AIChatResourceFields.syncFields(store, servers: manager())
        let interval = try field("sync.intervalSeconds", in: fields)
        let mode = try field("sync.mode", in: fields)
        let debounce = try field("sync.debounceMilliseconds", in: fields)
        let history = try field("sync.historyPolicy", in: fields)
        XCTAssertNil(interval.risk(for: task.id), "暂停计划修改间隔不应重复要求确认")
        XCTAssertNil(mode.risk(for: task.id), "暂停计划修改模式不应重复要求确认")
        XCTAssertNil(debounce.risk(for: task.id), "暂停计划修改合并时间不应重复要求确认")
        XCTAssertNotNil(history.risk(for: task.id), "版本保护修改始终可能清理历史，不能自动放行")
        try await update("sync.mode", .string("realtime"), id: task.id, in: fields)
        try await update("sync.debounceMilliseconds", .int(1000), id: task.id, in: fields)
        let edited = try XCTUnwrap(store.tasks.first)
        XCTAssertFalse(edited.enabled)
        var enable = edited
        enable.enabled = true
        XCTAssertFalse(store.savePlanEdit(enable, replacing: edited, approved: nil))
        XCTAssertTrue(store.watchStatus.isEmpty)
        XCTAssertTrue(store.running.isEmpty)
        var redirected = edited
        redirected.realtime?.executable = "/other"
        XCTAssertFalse(store.savePlanEdit(redirected, replacing: edited, approved: nil))
        await rejected { try await self.field("sync.mode", in: fields).write(.string("scheduled"), task.id) }
        XCTAssertEqual(store.tasks.first, edited)
    }

    func testServerMetadataKeepsEndpointCredentialAndDependencies() async throws {
        try prepare()
        let servers = manager()
        let server = Server(name: "数据库", host: "private.invalid", user: "private-user", credentialID: UUID())
        let credential = SSHCredential(id: server.credentialID, serverID: server.id, authentication: .password)
        try servers.saveServer(server, credential: credential, password: nil, adding: true, tagNames: ["应用", "开发"])
        let fields = AIChatResourceFields.serverFields(servers)
        let group = try field("serverGroup.exists", in: fields)
        let create = try XCTUnwrap(group.create)
        let id = try await create("开发")
        try await update("server.group", .string("开发"), id: server.id, in: fields)
        await rejected { try await group.write(.bool(false), id) }
        try await update("serverGroup.name", .string("测试"), id: id, in: fields)
        try await update("server.name", .string("测试数据库"), id: server.id, in: fields)
        try await update("server.favorite", .bool(true), id: server.id, in: fields)
        try await update("server.connectionTimeout", .int(12), id: server.id, in: fields)
        try await update("server.keepAliveInterval", .int(90), id: server.id, in: fields)
        try await update("server.notes", .string("private-note"), id: server.id, in: fields)
        try await update("server.tags", .string("开发"), id: server.id, in: fields)
        XCTAssertThrowsError(try field("server.tags", in: fields).validate(.string("不存在")))
        XCTAssertEqual(servers.tags(for: try XCTUnwrap(servers.servers.first)).map(\.name), ["开发"])
        XCTAssertFalse(String(describing: try group.targets?()).contains("private"))
        XCTAssertTrue(try field("server.notes", in: fields).privateValue)
        XCTAssertThrowsError(try field("server.connectionTimeout", in: fields).validate(.int(121)))
        let saved = try serverFile.loadOrMigrate()
        XCTAssertEqual(saved.credentials, [credential])
        XCTAssertEqual(saved.servers.first?.endpoint, server.endpoint)
        XCTAssertEqual(saved.servers.first?.groupID, id)
        XCTAssertEqual(saved.servers.first?.connectionTimeout, 12)
        XCTAssertEqual(saved.favoriteServerIDs, [server.id])
        XCTAssertTrue(servers.statuses.isEmpty)
        try await update("server.group", .string("未分组"), id: server.id, in: fields)
        try await update("serverGroup.exists", .bool(false), id: id, in: fields)
    }

    func testProjectAndLaunchpadEditsPreserveTargetsAndBlockNonemptyDeletion() async throws {
        try prepare()
        let file = LaunchpadPersistenceService(fileURL: root.appending(path: "launchpad.json"))
        let repository = LaunchpadRepository(persistence: file)
        let item = LaunchItem(name: "工具", category: .directory, target: .directory(path: "/private-directory"), bookmarkData: Data([1, 2]))
        try repository.add(item, capacity: 24)
        let favorites = AIChatResourceFields.launchpadFields(repository)
        try await update("launchpad.name", .string("常用工具"), id: item.id, in: favorites)
        let saved = try XCTUnwrap(file.load()?.items.first)
        XCTAssertEqual(saved.target, item.target)
        XCTAssertEqual(saved.bookmarkData, item.bookmarkData)
        repository.beginInteractiveMutation()
        await rejected { try await self.field("launchpad.name", in: favorites).write(.string("操作中"), item.id) }
        repository.cancelInteractiveMutation()
        XCTAssertEqual(repository.library.items.first?.name, "常用工具")

        let projects = ProjectStore(url: root.appending(path: "projects.json"))
        let fields = AIChatResourceFields.projectFields(projects)
        let exists = try field("project.exists", in: fields)
        let create = try XCTUnwrap(exists.create)
        let first = try await create("开发")
        let second = try await create("资料")
        try await update("project.name", .string("本地开发"), id: first, in: fields)
        try await update("project.pinned", .bool(true), id: first, in: fields)
        XCTAssertEqual(projects.selectedID, second)
        try await update("project.exists", .bool(false), id: second, in: fields)
        var project = try XCTUnwrap(projects.projects.first)
        project.dockerContainers = ["redis"]
        try projects.save(project)
        await rejected { try await exists.write(.bool(false), first) }
        XCTAssertEqual(projects.projects, [project])
        project.dockerContainers = []
        let shortcut = ProjectReference(kind: .shortcut, objectID: item.id)
        project.setLinked(true, shortcut)
        project.startup = [shortcut]
        try projects.save(project)
        await rejected { try await exists.write(.bool(false), first) }
        XCTAssertEqual(projects.projects, [project])
        XCTAssertNil(projects.launching)
    }

    func testPythonEnvironmentUpdatesDoNotChangePathOrLaunchInterpreter() async throws {
        try prepare()
        let file = root.appending(path: "python.json")
        let python = PythonEnvironmentStore(fileURL: file)
        let path = root.appending(path: "venv")
        try FileManager.default.createDirectory(at: path.appending(path: "bin"), withIntermediateDirectories: true)
        for name in ["pyvenv.cfg", "bin/activate", "bin/python"] { try Data().write(to: path.appending(path: name)) }
        let environment = PythonEnvironment(name: "开发环境", path: path.path, workingDirectory: root.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: environment.pythonPath)
        try python.save(environment)
        let fields = AIChatResourceFields.pythonFields(python)
        try await update("python.name", .string("项目环境"), id: environment.id, in: fields)
        try await update("python.terminalTarget", .string("system"), id: environment.id, in: fields)
        let saved = try XCTUnwrap(PythonEnvironmentStore(fileURL: file).environments.first)
        XCTAssertEqual(saved.path, path.path)
        XCTAssertEqual(saved.workingDirectory, environment.workingDirectory)
        XCTAssertEqual(saved.terminalTarget, .system)
    }

    func testProjectLinksAndStartupUseOnlyExistingNamesAndNeverStartTasks() async throws {
        try prepare()
        let project = WorkspaceProject(name: "开发")
        let projects = ProjectStore(url: root.appending(path: "projects.json"))
        try projects.save(project)
        let task = RunnerTask(name: "构建", command: "private-command", workingDirectoryPath: root.path,
                              launchMode: .temporary, environment: [])
        let runner = RunnerStore(persistence: runnerFile)
        try runner.saveTask(task, editing: false)
        let fields = AIChatResourceFields.make(runner: runner, servers: manager(),
                                               python: .init(fileURL: root.appending(path: "python.json")), sync: .init(fileURL: syncFile),
                                               archive: .init(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))), projects: projects,
                                               repository: .init(persistence: .init(fileURL: root.appending(path: "launchpad.json"))))
        XCTAssertEqual(fields.count, 44)
        XCTAssertEqual(fields.count, Set(fields.map(\.key)).count)
        for field in fields {
            if let reset = field.reset { XCTAssertNoThrow(try field.validate(reset), field.key) }
        }
        let startup = try field("project.startupTasks", in: fields)
        XCTAssertTrue(startup.privateValue)
        XCTAssertNotNil(startup.risk)
        XCTAssertThrowsError(try startup.validate(.string("其他")))
        await rejected { try await startup.write(.string(task.name), project.id) }
        try await update("project.tasks", .string(task.name), id: project.id, in: fields)
        try await update("project.startupTasks", .string(task.name), id: project.id, in: fields)
        await rejected { try await self.field("project.tasks", in: fields).write(.string(""), project.id) }
        XCTAssertEqual(projects.projects.first?.startup, [.init(kind: .task, objectID: task.id)])
        try await update("project.startupTasks", .string(""), id: project.id, in: fields)
        try await update("project.tasks", .string(""), id: project.id, in: fields)
        XCTAssertEqual(projects.projects.first, project)
        XCTAssertEqual(runner.snapshots[task.id]?.state, .stopped)
        try runner.saveTask(.init(name: task.name, command: task.command, workingDirectoryPath: root.path,
                                  launchMode: .temporary, environment: []), editing: false)
        XCTAssertThrowsError(try field("project.tasks", in: fields).validate(.string(task.name)))
    }

    func testArchiveDoesNotBootstrapOrOrganizeAndPreservesDirectoryExclusions() async throws {
        try prepare()
        let model = ArchiveViewModel(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let fields = AIChatResourceFields.archiveFields(model)
        let preference = try field("archive.preference", in: fields)
        XCTAssertThrowsError(try preference.targets?())
        XCTAssertFalse(model.isReady)
        let workspace = root.appending(path: "workspace", directoryHint: .isDirectory)
        let excluded = workspace.appending(path: "exclude", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: true)
        let service = try ArchiveService(directory: root.appending(path: "state", directoryHint: .isDirectory))
        let folder = ArchiveFolder(role: .workspace, url: workspace,
                                   bookmark: try SecurityScopedBookmarkService.makeWritableBookmark(for: workspace))
        try await service.configure(.init(folders: [folder, .init(role: .excluded, url: excluded)]))
        await model.bootstrap(service: service)
        XCTAssertThrowsError(try field("archive.excludedExtensions", in: fields).validate(.string("../../file")))
        try await update("archive.preference", .string("按类别整理"), id: folder.id, in: fields)
        try await update("archive.excludedExtensions", .string("log,zip"), id: folder.id, in: fields)
        try await update("archive.excludedKeywords", .string("原始,临时"), id: folder.id, in: fields)
        try await update("archive.maxMB", .int(100), id: folder.id, in: fields)
        let saved = await service.snapshot()
        XCTAssertEqual(saved.preference, "按类别整理")
        XCTAssertEqual(saved.configuration.exclusions.map(\.path), [excluded.path])
        XCTAssertEqual(saved.configuration.exclusionRules, .init(extensions: ["log", "zip"], keywords: ["原始", "临时"], maxBytes: 100_000_000))
        XCTAssertFalse(model.isRunning)
        XCTAssertFalse(model.isWatching)
        XCTAssertTrue(saved.operations.isEmpty)
    }
}
