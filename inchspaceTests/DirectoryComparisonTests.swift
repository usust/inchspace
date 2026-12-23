import XCTest
@testable import inchspace

@MainActor
final class DirectoryComparisonTests: XCTestCase {
    typealias Comparison = DirectoryComparison
    private let a = URL(filePath: "/sample/A", directoryHint: .isDirectory)
    private let b = URL(filePath: "/sample/B", directoryHint: .isDirectory)
    private let file = Comparison.Item.file(bytes: 19, seconds: 12, nanoseconds: 31)
    private func key(_ path: String) -> Data { Data(path.utf8) }

    func testLocalScanReportsMatchingAttributesWithoutClaimingMatchingContents() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let left = root.appending(path: "A", directoryHint: .isDirectory)
        let right = root.appending(path: "B", directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for (base, content) in [(left, "left"), (right, "b-42")] {
            let folder = base.appending(path: "docs", directoryHint: .isDirectory)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "data.txt")
            try Data(content.utf8).write(to: file)
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        let link = left.appending(path: "shortcut")
        try manager.createSymbolicLink(at: link, withDestinationURL: right)
        let model = DirectoryComparisonModel()
        model.setFolder(left, for: .a)
        model.setFolder(right, for: .b)
        model.start()
        try await wait { !model.isRunning }
        let report = try XCTUnwrap(model.report, model.message ?? "未生成报告")
        XCTAssertEqual(report.count(.differences), 0)
        XCTAssertEqual(report.count(.skipped), 1)
        XCTAssertEqual(report.count(.all), 3)
        model.filter = .same
        try await wait { !model.isFiltering }
        XCTAssertEqual(model.page.rows.map(\.path), ["docs", "docs/data.txt"])
        XCTAssertEqual(model.page.rows.map(\.title), ["同为目录", "属性相同"])
        model.filter = .skipped
        try await wait { !model.isFiltering }
        XCTAssertEqual(model.page.rows.map(\.path), ["shortcut"])
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), right.path)
        XCTAssertEqual(try Data(contentsOf: left.appending(path: "docs/data.txt")), Data("left".utf8))
        XCTAssertEqual(try Data(contentsOf: right.appending(path: "docs/data.txt")), Data("b-42".utf8))
    }

    func testClassifiesEachMetadataDifferenceWithoutConflatingDirectoriesAndFiles() async throws {
        var left: Comparison.Tree = [:]
        var right: Comparison.Tree = [:]
        for name in ["nanos", "size", "both", "type", "equal", "only-a"] { left[key(name)] = file }
        right[key("nanos")] = .file(bytes: 19, seconds: 12, nanoseconds: 32)
        right[key("size")] = .file(bytes: 20, seconds: 12, nanoseconds: 31)
        right[key("both")] = .file(bytes: 18, seconds: 13, nanoseconds: 31)
        right[key("type")] = .directory
        right[key("equal")] = file
        right[key("only-b")] = .directory
        left[key("docs")] = .directory
        right[key("docs")] = .directory
        let date = Date(timeIntervalSince1970: 123)
        let report = try await Comparison.Report.compare(.init(a: left, b: right), date: date)
        XCTAssertEqual(report.date, date)
        XCTAssertEqual(report.count(.all), 8)
        XCTAssertEqual(report.count(.same), 2)
        XCTAssertEqual(report.count(.changed), 4)
        XCTAssertEqual(report.count(.onlyA), 1)
        XCTAssertEqual(report.count(.onlyB), 1)
        XCTAssertEqual(report.count(.differences), 6)
        let changed = try await report.page(0, filter: .changed, query: "")
        XCTAssertEqual(changed.rows.map(\.path), ["both", "nanos", "size", "type"])
        XCTAssertEqual(changed.rows.map(\.title), ["大小和修改时间不同", "修改时间不同", "大小不同", "类型不同"])
        let same = try await report.page(0, filter: .same, query: "")
        XCTAssertEqual(same.rows.map(\.title), ["同为目录", "属性相同"])
    }

    func testSkippedSubtreeMasksTheOtherSideButNotSimilarSiblingNames() async throws {
        let left: Comparison.Tree = [key("app"): .skipped("符号链接"), key("pkg"): .directory,
                                     key("pkg/child"): file, key("pipe"): .skipped("特殊文件")]
        let right: Comparison.Tree = [key("app"): .directory, key("app/config"): .directory,
                                      key("app/config/x"): file, key("app-data"): .directory,
                                      key("app-data/x"): file, key("apple"): file,
                                      key("pkg"): .skipped("应用或文档包"), key("pipe"): .skipped("特殊文件")]
        let report = try await Comparison.Report.compare(.init(a: left, b: right))
        let unmatched = try await report.page(0, filter: .differences, query: "")
        XCTAssertEqual(unmatched.rows.map(\.path), ["app-data", "app-data/x", "apple"])
        XCTAssertEqual(report.count(.skipped), 3)
        XCTAssertEqual(report.count(.all), 6)
        XCTAssertEqual(report.count(.onlyA), 0)
        XCTAssertEqual(report.count(.same), 0)
        let skips = try await report.page(0, filter: .skipped, query: "APP")
        XCTAssertEqual(skips.rows.first?.a, .skipped("符号链接"))
        XCTAssertEqual(skips.count, 1)
    }

    func testPathMatchingUsesOriginalBytesAndEscapesAmbiguousNamesInPresentation() async throws {
        let path = "line\n\t\r\u{202E}.txt"
        let literal = #"line\n\t\r\u{202E}.txt"#
        let left: Comparison.Tree = [key("A"): file, key("café"): file, key(path): file]
        let right: Comparison.Tree = [key("a"): file, key("cafe\u{301}"): file, key(literal): file]
        let report = try await Comparison.Report.compare(.init(a: left, b: right))
        XCTAssertEqual(report.count(.onlyA), 3)
        XCTAssertEqual(report.count(.onlyB), 3)
        let cafe = try await report.page(0, filter: .all, query: "CAFÉ")
        XCTAssertEqual(Set(cafe.rows.map(\.id)), [key("café"), key("cafe\u{301}")])
        XCTAssertEqual(Comparison.displayPath(key(path)), literal)
        XCTAssertEqual(Comparison.displayPath(key(literal)), #"line\\n\\t\\r\\u{202E}.txt"#)
        XCTAssertEqual(Comparison.displayPath(key("🧑‍💻/a")), "🧑‍💻/a")
        XCTAssertEqual(Comparison.displayPath(key("a\u{7F}\u{85}b")), #"a\u{7F}\u{85}b"#)
        XCTAssertEqual(Comparison.displayPath(key("\\")), #"\\"#)
    }

    func testOptimizedComparisonKeepsByteOrderForPrefixesSlicesAndUnicode() {
        let prefix = String(repeating: "long/", count: 145)
        let names = ["", "a", "a/", "a/b", "a-", "aa", "a0", "A", "a\0b", "a\u{7F}", "a\\", "文件", "👨‍💻", "é", "e\u{301}",
                     prefix, prefix + "t", prefix + "z", prefix + "T"]
        let inputs = names.map(key) + names.map { key("drop/" + $0).dropFirst(5) }
        for a in inputs {
            for b in inputs {
                XCTAssertEqual(Comparison.pathPrecedes(a, b), a.lexicographicallyPrecedes(b))
            }
        }
        XCTAssertEqual(inputs.sorted(by: Comparison.pathPrecedes), inputs.sorted { $0.lexicographicallyPrecedes($1) })
    }

    func testEmptyTreesAndClampedPageBounds() async throws {
        let empty = try await Comparison.Report.compare(.init(a: [:], b: [:]))
        let initial = try await empty.page(100, filter: .differences, query: "")
        XCTAssertTrue(initial.rows.isEmpty)
        XCTAssertEqual(initial.index, 0)
        XCTAssertEqual(initial.pages, 1)
        let items = Dictionary(uniqueKeysWithValues: (0...205).map { (key(String(format: "%04d", $0)), file) })
        let report = try await Comparison.Report.compare(.init(a: items, b: [:]))
        let first = try await report.page(-5, filter: .onlyA, query: "")
        let last = try await report.page(.max, filter: .onlyA, query: "")
        XCTAssertEqual(first.rows.count, 100)
        XCTAssertEqual(first.index, 0)
        XCTAssertEqual(last.rows.map(\.path), ["0200", "0201", "0202", "0203", "0204", "0205"])
        XCTAssertEqual(last.index, 2)
        XCTAssertEqual(last.pages, 3)
        XCTAssertEqual(last.count, 206)
        let smaller = try await report.page(2, filter: .onlyA, query: "020")
        XCTAssertEqual(smaller.index, 0)
        XCTAssertEqual(smaller.count, 7)
    }

    func testRunningReaderCancellationDrainsAndLateCallbacksCannotPublish() async throws {
        let fake = ControlledScan()
        let model = DirectoryComparisonModel { _, _, update in try await fake.read(update) }
        model.setFolder(a, for: .a)
        model.setFolder(a, for: .b)
        XCTAssertFalse(model.canStart)
        XCTAssertNotNil(model.message)
        model.setFolder(b, for: .b)
        XCTAssertTrue(model.canStart)
        XCTAssertEqual(fake.calls, 0)
        model.start()
        try await wait { fake.calls == 1 }
        let oldProgress = try XCTUnwrap(fake.progress)
        oldProgress(128)
        try await wait { model.progress == 128 }
        model.leave()
        model.start()
        XCTAssertTrue(model.isCancelling)
        XCTAssertTrue(model.wasCancelled)
        XCTAssertTrue(model.isRunning)
        XCTAssertFalse(model.canStart)
        XCTAssertEqual(fake.calls, 1)
        fake.complete(.success(.init(a: [key("old"): file], b: [:])))
        try await wait { !model.isRunning }
        XCTAssertNil(model.report)
        XCTAssertTrue(model.canStart)
        XCTAssertFalse(model.isCancelling)
        model.start()
        XCTAssertFalse(model.wasCancelled)
        try await wait { fake.calls == 2 }
        oldProgress(999)
        fake.progress?(40)
        try await wait { model.progress > 0 }
        XCTAssertEqual(model.progress, 40)
        fake.complete(.success(.init(a: [:], b: [key("new"): file])))
        try await wait { !model.isRunning }
        XCTAssertEqual(model.page.rows.map(\.path), ["new"])
        XCTAssertNil(model.message)
        model.start()
        XCTAssertNil(model.report)
        try await wait { fake.calls == 3 }
        fake.complete(.failure(CocoaError(.fileReadNoPermission)))
        try await wait { !model.isRunning }
        XCTAssertNil(model.report)
        XCTAssertTrue(model.page.rows.isEmpty)
        XCTAssertNotNil(model.message)
        XCTAssertFalse(model.wasCancelled)
    }

    func testChangingEitherFolderAndClearingInvalidatesTheReportAndPendingSearch() async throws {
        let items = Dictionary(uniqueKeysWithValues: (0...205).map { (key(String(format: "%04d", $0)), file) })
        let model = DirectoryComparisonModel { _, _, _ in .init(a: items, b: [:]) }
        model.setFolder(a, for: .a)
        model.setFolder(b, for: .b)
        model.start()
        try await wait { !model.isRunning }
        model.movePage(1)
        try await wait { !model.isFiltering }
        XCTAssertEqual(model.page.index, 1)
        model.filter = .onlyB
        model.query = "ignored"
        model.filter = .onlyA
        model.query = "020"
        try await wait { !model.isFiltering }
        XCTAssertEqual(model.page.index, 0)
        XCTAssertEqual(model.page.count, 7)
        model.query = "019"
        model.setFolder(b.appending(path: "other"), for: .b)
        await Task.yield()
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isFiltering)
        XCTAssertEqual(model.filter, .differences)
        XCTAssertTrue(model.query.isEmpty)
        XCTAssertTrue(model.page.rows.isEmpty)
        model.start()
        model.clear()
        try await wait { !model.isRunning }
        XCTAssertNil(model.url(.a))
        XCTAssertNil(model.url(.b))
        XCTAssertNil(model.report)
        XCTAssertNil(model.message)
    }

    func testInvalidSelectionCannotLeaveOldFolderOrResultsAndLocalhostIsLocal() async throws {
        let model = DirectoryComparisonModel { _, _, _ in .init(a: [:], b: [:]) }
        model.setFolder(try XCTUnwrap(URL(string: "file://localhost/sample/A/")), for: .a)
        model.setFolder(b, for: .b)
        XCTAssertTrue(model.canStart)
        model.start()
        try await wait { !model.isRunning }
        XCTAssertNotNil(model.report)
        model.setFolder(try XCTUnwrap(URL(string: "file://other.example/sample/A/")), for: .a)
        XCTAssertNil(model.report)
        XCTAssertNil(model.url(.a))
        XCTAssertEqual(model.url(.b), b)
        XCTAssertFalse(model.canStart)
        XCTAssertNotNil(model.message)
    }

    private func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private final class ControlledScan {
        var progress: (@Sendable (Int) -> Void)?
        var calls = 0
        private var reader: CheckedContinuation<Comparison.Snapshots, Error>?

        func read(_ update: @escaping @Sendable (Int) -> Void) async throws -> Comparison.Snapshots {
            try await withCheckedThrowingContinuation { continuation in
                progress = update
                calls += 1
                reader = continuation
            }
        }

        func complete(_ result: Result<Comparison.Snapshots, Error>) {
            reader?.resume(with: result)
            reader = nil
        }
    }
}
