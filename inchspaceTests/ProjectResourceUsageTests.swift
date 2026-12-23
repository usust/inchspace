import XCTest
@testable import inchspace

@MainActor
final class ProjectResourceUsageTests: XCTestCase {
    private typealias Usage = ProjectResourceUsage

    private func ref(_ kind: ProjectReference.Kind = .task) -> ProjectReference {
        ProjectReference(kind: kind, objectID: UUID())
    }

    func testCountsAndPositionsIncludeEveryDirectReferenceAndEveryStartupSlot() async throws {
        let sharedID = UUID()
        let task = ProjectReference(kind: .task, objectID: sharedID)
        let shortcut = ProjectReference(kind: .shortcut, objectID: sharedID)
        let server = ProjectReference(kind: .server, objectID: sharedID)
        let missing = ref(), sync = ref(.sync), python = ref(.python), chat = ref(.conversation)
        let a = WorkspaceProject(name: "甲", resources: [missing, server, task, shortcut, sync, python, chat],
                                 startup: [missing, task, shortcut])
        let b = WorkspaceProject(name: "乙", resources: [server, shortcut, task, missing], startup: [shortcut])
        let c = WorkspaceProject(name: "丙", resources: [shortcut, task], startup: [task])
        let report = try await Usage.build(.init(projects: [a, b, c], labels: [
            .init(id: task, title: "构建", relocate: true), .init(id: server, title: "本机"),
            .init(id: shortcut, title: "文档", relocate: true), .init(id: python, title: "环境"),
            .init(id: sync, title: "发布", relocate: true)
        ], unknown: [.conversation]))
        XCTAssertEqual(report.projectCount, 3)
        XCTAssertEqual(report.associationCount, 13)
        XCTAssertEqual(report.startupCount, 5)
        XCTAssertEqual(report.rows.map(\.id), [task, shortcut, missing, server, sync, python, chat])
        XCTAssertEqual(report.rows.map(\.status), [.listed, .relocate, .unlisted, .listed, .listed, .listed, .unknown])
        XCTAssertEqual(report.rows.map(\.startupCount), [2, 2, 1, 0, 0, 0, 0])
        let taskRow = try XCTUnwrap(report.rows.first)
        XCTAssertEqual(taskRow.links, [
            .init(id: a.id, name: "甲", position: 3, startupNumber: 2),
            .init(id: b.id, name: "乙", position: 3, startupNumber: nil),
            .init(id: c.id, name: "丙", position: 2, startupNumber: 1)
        ])
        let folder = try XCTUnwrap(report.rows.first { $0.id == shortcut })
        XCTAssertEqual(folder.links.map(\.position), [4, 2, 1])
        XCTAssertEqual(folder.links.map(\.startupNumber), [3, 1, nil])
    }

    func testResourceQualifiersPrecedeRankingAndUnlinkedProjectsCountForNameDisambiguation() async throws {
        let first = ref(), common = ref(), otherKind = ref(.sync), missing1 = ref(), missing2 = ref()
        let a = WorkspaceProject(name: "Docs", resources: [first, otherKind, missing1, common, missing2])
        let empty = WorkspaceProject(name: "docs")
        let b = WorkspaceProject(name: "DOCS", resources: [common, missing2])
        let snapshot = Usage.Snapshot(projects: [a, empty, b], labels: [
            .init(id: common, title: "build"), .init(id: otherKind, title: "Build"), .init(id: first, title: "Build")
        ], unknown: [])
        let report = try await Usage.build(snapshot)
        XCTAssertEqual(report.projectCount, 3)
        XCTAssertEqual(report.rows.map(\.id), [common, missing2, first, otherKind, missing1])
        XCTAssertEqual(report.rows.map(\.qualifier), ["2/2", "2/2", "1/2", nil, "1/2"])
        XCTAssertEqual(report.rows.first?.links.map(\.name), ["Docs · 1/3", "DOCS · 3/3"])
        let repeated = try await Usage.build(snapshot)
        XCTAssertNotEqual(report.id, repeated.id)
        XCTAssertEqual(report.rows, repeated.rows)
    }

    func testUnreadableSourceTakesPrecedenceAndEvenIdenticalDuplicateLabelsAreAmbiguous() async throws {
        let unknown = ref(.server), conflicting = ref(.shortcut), identical = ref(.shortcut), missing = ref(.shortcut)
        let project = WorkspaceProject(name: "甲", resources: [unknown, conflicting, identical, missing],
                                       startup: [conflicting, identical])
        let labels: [Usage.Label] = [
            .init(id: unknown, title: "PrivateA"), .init(id: unknown, title: "PrivateB"),
            .init(id: conflicting, title: "PrivateC", relocate: true), .init(id: conflicting, title: "PrivateD"),
            .init(id: identical, title: "PrivateE"), .init(id: identical, title: "PrivateE")
        ]
        let snapshot = Usage.Snapshot(projects: [project], labels: labels, unknown: [.server])
        XCTAssertEqual(snapshot, Usage.Snapshot(projects: [project], labels: labels.dropFirst(2).reversed(), unknown: [.server]))
        let report = try await Usage.build(snapshot)
        XCTAssertEqual(report.rows.map(\.status), [.unknown, .duplicate, .duplicate, .unlisted])
        XCTAssertEqual(report.rows.map(\.qualifier), [nil, "1/3", "2/3", "3/3"])
        XCTAssertEqual(report.rows.map { $0.links.first?.startupNumber }, [nil, 1, 2, nil])
        XCTAssertFalse(String(reflecting: snapshot).contains("Private"))
        XCTAssertFalse(String(reflecting: report).contains("Private"))
    }

    func testTitlesAreBoundedAndRedactedBeforeNumberingIncludingProjectNames() async throws {
        let uuid = UUID().uuidString
        let hidden = ["https://private.example/secret", "/private/fixture", "C:\\private", "private\ncommand",
                      "private\u{202e}control", "private\u{fe0f}", "private\u{200B}", uuid,
                      String(repeating: "P", count: 49), "private" + String(repeating: "\u{301}", count: 100_000)]
        let longest = String(repeating: "中", count: 48)
        let labels = (hidden + [longest, "  版本 A-1 + 2（甲）  ", " "]).map { Usage.Label(id: ref(), title: $0) }
        let a = WorkspaceProject(name: "/private/project", resources: labels.map(\.id))
        let b = WorkspaceProject(name: "private\u{0000}hidden", resources: [labels[0].id])
        let snapshot = Usage.Snapshot(projects: [a, b], labels: labels, unknown: [])
        let report = try await Usage.build(snapshot)
        XCTAssertEqual(report.rows.prefix(hidden.count).map(\.title), Array(repeating: "名称已隐藏", count: hidden.count))
        XCTAssertEqual(report.rows.prefix(hidden.count).map(\.qualifier), (1...hidden.count).map { "\($0)/\(hidden.count)" })
        XCTAssertEqual(report.rows.suffix(3).map(\.title), [longest, "版本 A-1 + 2（甲）", "未命名"])
        XCTAssertEqual(report.rows.first?.links.map(\.name), ["名称已隐藏 · 1/2", "名称已隐藏 · 2/2"])
        for item in [String(reflecting: snapshot), String(reflecting: report)] {
            XCTAssertFalse(item.contains("private"))
            XCTAssertFalse(item.contains(uuid))
        }
    }

    func testSnapshotIgnoresUnreferencedStatePinAndLabelOrderingButTracksRelevantChanges() {
        let folder = ref(.shortcut), task = ref(), spare = ref()
        let a = WorkspaceProject(name: "开发", resources: [folder, task], startup: [task, folder])
        let b = WorkspaceProject(name: "维护", resources: [task])
        let labels: [Usage.Label] = [.init(id: folder, title: "目录"), .init(id: task, title: "执行")]
        let original = Usage.Snapshot(projects: [a, b], labels: labels, unknown: [])
        var edited = a
        edited.pinned.toggle()
        let reordered: [Usage.Label] = [labels[1], .init(id: spare, title: "未引用"), labels[0]]
        XCTAssertEqual(original, Usage.Snapshot(projects: [edited, b], labels: reordered, unknown: [.server, .sync]))
        XCTAssertNotEqual(original, Usage.Snapshot(projects: [a, b], labels: labels, unknown: [.task]))
        XCTAssertNotEqual(original, Usage.Snapshot(projects: [b, a], labels: labels, unknown: []))
        XCTAssertNotEqual(original, Usage.Snapshot(projects: [a], labels: labels, unknown: []))
        for changed in [[labels[0]], [labels[0], labels[1], labels[1]],
                        [labels[0], .init(id: task, title: "构建")], [.init(id: folder, title: "目录", relocate: true), labels[1]]] {
            XCTAssertNotEqual(original, Usage.Snapshot(projects: [a, b], labels: changed, unknown: []))
        }
        edited = a
        edited.moveStartup(task, by: -1)
        XCTAssertNotEqual(original, Usage.Snapshot(projects: [edited, b], labels: labels, unknown: []))
        edited = a
        edited.startup.remove(task)
        XCTAssertNotEqual(original, Usage.Snapshot(projects: [edited, b], labels: labels, unknown: []))
        edited = a
        edited.replace(task, with: spare)
        XCTAssertNotEqual(original, Usage.Snapshot(projects: [edited, b], labels: labels, unknown: []))
        edited = a
        edited.name = "测试"
        XCTAssertNotEqual(original, Usage.Snapshot(projects: [edited, b], labels: labels, unknown: []))
    }

    func testEmptyLibraryAndEmptyProjectsDoNotIncludeUnlinkedLabels() async throws {
        for projects in [[], [WorkspaceProject(name: "新项目")]] {
            let empty = Usage.Snapshot(projects: projects, labels: [.init(id: ref(), title: "无关")], unknown: [.python])
            let report = try await Usage.build(empty)
            XCTAssertEqual(report.projectCount, projects.count)
            XCTAssertEqual(report.associationCount, 0)
            XCTAssertEqual(report.startupCount, 0)
            XCTAssertTrue(report.rows.isEmpty)
        }
    }

    func testInconsistentProjectIdentityOrStartupCannotProducePartialResults() async throws {
        let a = ref(), b = ref(.server)
        let project = WorkspaceProject(name: "甲", resources: [a])
        for invalid in [[project, project], [WorkspaceProject(name: "乙", resources: [a, b, a])],
                        [WorkspaceProject(name: "丙", resources: [b], startup: [b])],
                        [WorkspaceProject(name: "丁", resources: [b], startup: [a])]] {
            do {
                _ = try await Usage.build(.init(projects: invalid, labels: [], unknown: []))
                XCTFail("Invalid project links were accepted")
            } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadCorruptFile) }
        }
    }

    func testLargeSharedLibraryAndCancellation() async throws {
        let references = (0..<101).map { _ in ref() }
        let projects = (0..<120).map { index in
            WorkspaceProject(name: "项目 \(index)", resources: references, startup: Set(references.suffix(2)))
        }
        let snapshot = Usage.Snapshot(projects: projects, labels: [], unknown: [])
        let report = try await Usage.build(snapshot)
        XCTAssertEqual(report.associationCount, 12_120)
        XCTAssertEqual(report.startupCount, 240)
        XCTAssertEqual(report.rows.map(\.id), references)
        XCTAssertEqual(report.rows.last?.links.map(\.id), projects.map(\.id))
        XCTAssertEqual(report.rows.last?.links.last?.startupNumber, 2)
        for input in [snapshot, Usage.Snapshot(projects: [], labels: [], unknown: [])] {
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await Usage.build(input)
            }
            do {
                _ = try await cancelled.value
                XCTFail("Cancelled build returned a report")
            } catch is CancellationError {}
        }
    }
}
