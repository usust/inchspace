import XCTest
@testable import inchspace

@MainActor
final class RunnerTaskSearchTests: XCTestCase {
    private let web = RunnerTaskGroup(name: "Web 服务")
    private let build = RunnerTaskGroup(name: "构建")
    private let empty = RunnerTaskGroup(name: "空分组")

    private func task(_ name: String, group: RunnerTaskGroup? = nil, port: Int? = nil, favorite: Bool = false) -> RunnerTask {
        RunnerTask(name: name, command: "fixture-command", workingDirectoryPath: "/fixture-directory",
                   launchMode: .temporary, environment: [.init(key: "FIXTURE", value: "fixture-secret")],
                   port: port, groupID: group?.id, isFavorite: favorite)
    }

    private func store(_ tasks: [RunnerTask]) throws -> RunnerStore {
        let directory = URL.temporaryDirectory.appending(path: "RunnerTaskSearch-\(UUID())", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let persistence = RunnerPersistence(fileURL: directory.appending(path: "tasks.json"))
        try persistence.save(RunnerLibrary(tasks: tasks, taskGroups: [web, build, empty]))
        return RunnerStore(persistence: persistence)
    }

    func testMultiwordSearchPreservesSectionAndTaskOrderAndDoesNotSearchPrivateFields() throws {
        let first = task("预览 API", group: web, port: 3000)
        let second = task("预览 API", group: web, port: 3001)
        let third = task("预览 API", group: build, port: 3000)
        var fourth = task("部署")
        fourth.webURL = URL(string: "https://fixture.invalid:8443")
        let store = try store([third, fourth, first, second])
        let tasks = store.tasks
        func search(_ query: String) -> RunnerTaskResults {
            RunnerTaskFilter(query: query).results(in: store, favoritesOnly: false, revealing: nil)
        }
        XCTAssertEqual(search("\t \n").sections.map(\.title), [web.name, build.name, empty.name, "未分组"])
        XCTAssertEqual(search(" api ").sections.flatMap(\.tasks).map(\.id), [first.id, second.id, third.id])
        XCTAssertNil(search(" api ").onlyMatch)
        XCTAssertEqual(search("3001\tWEB  aPi ").onlyMatch, second.id)
        XCTAssertEqual(search("未分组 部署").onlyMatch, fourth.id)
        for hidden in ["fixture", "fixture-command", "fixture-directory", "fixture-secret", "8443", "空分组", "3000 部署"] {
            let result = search(hidden)
            XCTAssertTrue(result.sections.isEmpty, hidden)
            XCTAssertEqual(result.count, 0)
            XCTAssertNil(result.onlyMatch)
        }
        XCTAssertEqual(store.tasks, tasks)
        XCTAssertTrue(store.history.records.isEmpty)
        XCTAssertTrue(store.snapshots.values.allSatisfy { $0.state == .stopped })
        XCTAssertNil(store.requestedLogTaskID)
    }

    func testStateIsLiveAndIndependentOfRuntimeDetails() {
        let tasks = (0..<6).map { task("API \($0)", group: web) }
        let states: [RunnerTaskState] = [.starting, .running, .paused, .stopped, .failed]
        var snapshots = Dictionary(uniqueKeysWithValues: zip(tasks, states).map { task, state in
            (task.id, RunnerTaskSnapshot(id: task.id, state: state, pid: 22440,
                                         logs: [.init(timestamp: .now, message: "fixture-log", isError: true)],
                                         detectedWebURL: URL(string: "http://localhost:4400")))
        })
        func results(_ status: RunnerTaskFilter.Status, _ query: String = "") -> RunnerTaskResults {
            RunnerTaskResults(sections: [.init(group: web, tasks: tasks)], filter: .init(query: query, status: status),
                              favoritesOnly: false, revealing: nil) { snapshots[$0]?.state }
        }
        XCTAssertEqual(results(.active).sections.flatMap(\.tasks), Array(tasks.prefix(3)))
        XCTAssertEqual(results(.stopped).sections.flatMap(\.tasks), [tasks[3], tasks[5]])
        XCTAssertEqual(results(.failed).onlyMatch, tasks[4].id)
        XCTAssertEqual(results(.active, "2").onlyMatch, tasks[2].id)
        for query in ["fixture-log", "4400", "22440", "localhost"] { XCTAssertEqual(results(.active, query).count, 0) }
        snapshots[tasks[2].id]?.state = .failed
        XCTAssertTrue(results(.active, "2").sections.isEmpty)
        XCTAssertEqual(results(.failed, "2").onlyMatch, tasks[2].id)
        XCTAssertNil(results(.failed).onlyMatch)
    }

    func testTemporaryRouteDoesNotCountAsAMatchOrStealReturn() throws {
        let outOfScope = task("API", group: web)
        let first = task("API", group: web, favorite: true)
        let second = task("CLI", group: build, favorite: true)
        let store = try store([outOfScope, first, second])
        let filter = RunnerTaskFilter(query: "api")
        for id in [outOfScope.id, second.id] {
            let result = filter.results(in: store, favoritesOnly: true, revealing: id)
            XCTAssertEqual(result.count, 1)
            XCTAssertEqual(result.extraID, id)
            XCTAssertEqual(result.onlyMatch, first.id)
            XCTAssertEqual(result.sections.flatMap(\.tasks).count, 2)
            XCTAssertEqual(result.sections.flatMap { result.matches(in: $0) }.map(\.id), [first.id])
        }
        let included = filter.results(in: store, favoritesOnly: true, revealing: first.id)
        XCTAssertEqual(included.sections.flatMap(\.tasks).map(\.id), [first.id])
        XCTAssertNil(included.extraID)
        XCTAssertEqual(included.onlyMatch, first.id)
        let missing = filter.results(in: store, favoritesOnly: true, revealing: UUID())
        XCTAssertNil(missing.extraID)
        let excluded = RunnerTaskFilter(status: .active).results(in: store, favoritesOnly: true, revealing: first.id)
        XCTAssertEqual(excluded.sections.flatMap(\.tasks).map(\.id), [first.id])
        XCTAssertEqual(excluded.extraID, first.id)
        XCTAssertEqual(excluded.count, 0)
        XCTAssertNil(excluded.onlyMatch)
        XCTAssertTrue(excluded.sections.flatMap { excluded.matches(in: $0) }.isEmpty)
    }

    func testNoFavoritesFallsBackAndOriginalGroupOrderSurvivesLastFavoriteRemoval() throws {
        let first = task("API", group: web, favorite: true)
        let second = task("CLI", group: build)
        let store = try store([first, second])
        func results(_ query: String = "", revealing id: UUID? = nil) -> RunnerTaskResults {
            RunnerTaskFilter(query: query).results(in: store, favoritesOnly: true, revealing: id)
        }
        XCTAssertEqual(results().onlyMatch, first.id)
        XCTAssertEqual(results(revealing: second.id).extraID, second.id)
        XCTAssertTrue(results("CLI").sections.isEmpty)
        store.toggleFavorite(first.id)
        XCTAssertEqual(results("CLI").onlyMatch, second.id)
        XCTAssertEqual(results().sections.map(\.title), [web.name, build.name, empty.name])
        XCTAssertNil(results(revealing: second.id).extraID)
        XCTAssertEqual(results(revealing: second.id).count, 2)
        store.delete(second.id)
        XCTAssertEqual(results().onlyMatch, first.id)
        XCTAssertTrue(results("CLI", revealing: second.id).sections.isEmpty)
        store.delete(first.id)
        XCTAssertEqual(results().count, 0)
        XCTAssertTrue(results("API").sections.isEmpty)
    }
}
