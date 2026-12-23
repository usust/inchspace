import Darwin
import Foundation
import Synchronization
import XCTest
@testable import inchspace

@MainActor
final class DirectoryScannerTests: XCTestCase {
    private struct Fixture {
        let base = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var a: URL { base.appending(path: "left", directoryHint: .isDirectory) }
        var b: URL { base.appending(path: "left-more", directoryHint: .isDirectory) }

        init() throws {
            try folder(a)
            try folder(b)
        }

        func folder(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        func close() { try? FileManager.default.removeItem(at: base) }
    }

    private func rejected(_ a: URL, _ b: URL, side: DirectoryComparison.Side, reason: String,
                          limits: DirectoryScanner.Limits = .init(), progress: @escaping @Sendable (Int) -> Void = { _ in },
                          file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await DirectoryScanner.scan(a, b, limits: limits, progress: progress)
            XCTFail("Unexpected partial scan", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("\(side.rawValue) 侧"), error.localizedDescription, file: file, line: line)
            XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription, file: file, line: line)
        }
    }

    private func rejected(_ folder: URL, reason: String, limits: DirectoryScanner.Limits = .init(),
                          progress: @escaping @Sendable (Int) -> Void = { _ in },
                          file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await DirectoryScanner.scan(folder, limits: limits, progress: progress)
            XCTFail("Unexpected partial tree", file: file, line: line)
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains(reason), message, file: file, line: line)
            for forbidden in ["A 侧", "B 侧", "对比", "private-name", folder.path] {
                XCTAssertFalse(message.contains(forbidden), message, file: file, line: line)
            }
        }
    }

    func testSingleRootExcludesItselfAndCollectsSkippedEntriesWithoutDescending() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let root = fixture.a.appending(path: "CON", directoryHint: .isDirectory)
        try fixture.folder(root)
        let updates = Mutex<[Int]>([])
        let empty = try await DirectoryScanner.scan(root) { count in updates.withLock { $0.append(count) } }
        XCTAssertTrue(empty.isEmpty)
        try fixture.folder(root.appending(path: ".hidden"))
        try fixture.folder(root.appending(path: "Tool.app/inside"))
        let file = root.appending(path: ".hidden/aux.txt")
        try Data([1, 2, 3]).write(to: file)
        XCTAssertEqual(chmod(file.path, 0), 0)
        try Data().write(to: root.appending(path: ".note.icloud"))
        XCTAssertEqual(symlink(".hidden", root.appending(path: "link?").path), 0)
        XCTAssertEqual(mkfifo(root.appending(path: "pipe").path, 0o600), 0)
        let tree = try await DirectoryScanner.scan(root) { count in updates.withLock { $0.append(count) } }
        XCTAssertEqual(updates.withLock { $0 }, [0, 6])
        XCTAssertEqual(tree[Data(".hidden".utf8)], .directory)
        XCTAssertEqual(tree[Data(".hidden/aux.txt".utf8)]?.fileBytes, 3)
        XCTAssertEqual(tree[Data("Tool.app".utf8)], .skipped("应用或文档包"))
        XCTAssertEqual(tree[Data(".note.icloud".utf8)], .skipped("未下载的占位项"))
        XCTAssertEqual(tree[Data("link?".utf8)], .skipped("符号链接"))
        XCTAssertEqual(tree[Data("pipe".utf8)], .skipped("特殊文件"))
        try FileManager.default.removeItem(at: root)
        let review = try await WindowsFilenameReview.build(tree)
        XCTAssertEqual(review.skippedCount, 4)
        XCTAssertEqual(review.page(0).rows.map(\.path), [".hidden/aux.txt"])
    }

    func testSingleRootEnforcesLimitsAndHidesPathsOnFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let sub = fixture.a.appending(path: "private-name")
        try fixture.folder(sub)
        let file = sub.appending(path: "日")
        try Data().write(to: file)
        let size = "private-name".utf8.count + "private-name/日".utf8.count
        let exact = try await DirectoryScanner.scan(fixture.a, limits: .init(items: 2, depth: 2, pathBytes: size)) { _ in }
        XCTAssertEqual(exact.count, 2)
        await rejected(fixture.a, reason: "1 项", limits: .init(items: 1))
        await rejected(fixture.a, reason: "1 层", limits: .init(depth: 1))
        await rejected(fixture.a, reason: "字节", limits: .init(pathBytes: size - 1))
        await rejected(file, reason: "无法读取")
        await rejected(try XCTUnwrap(URL(string: "file://invalid.example/private-name")), reason: "本机")
        let link = fixture.base.appending(path: "private-name-alias")
        XCTAssertEqual(symlink(fixture.a.path, link.path), 0)
        await rejected(link, reason: "符号链接")
    }

    func testSingleRootVerifiesMetadataAndRootAfterFinalProgress() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let file = fixture.a.appending(path: "private-name")
        try Data([0, 1]).write(to: file)
        await rejected(fixture.a, reason: "变化") { count in
            XCTAssertEqual(count, 1)
            XCTAssertEqual(truncate(file.path, 1), 0)
        }
        let root = fixture.a.path, moved = fixture.base.appending(path: "moved").path
        await rejected(fixture.a, reason: "变化") { _ in
            XCTAssertEqual(rename(root, moved), 0)
            XCTAssertEqual(mkdir(root, 0o700), 0)
        }
    }

    func testSingleRootProgressDoesNotRepeatAndCancellationDiscardsResults() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        for index in 0..<128 { try Data().write(to: fixture.a.appending(path: "file-\(index)")) }
        let updates = Mutex<[Int]>([])
        _ = try await DirectoryScanner.scan(fixture.a) { count in updates.withLock { $0.append(count) } }
        XCTAssertEqual(updates.withLock { $0 }, [128])
        for root in [fixture.a, fixture.b] {
            let task = Task {
                try await DirectoryScanner.scan(root) { _ in withUnsafeCurrentTask { $0?.cancel() } }
            }
            do {
                _ = try await task.value
                XCTFail("Cancelled scan returned a tree")
            } catch is CancellationError {}
        }
    }

    func testEmptyAndHiddenDirectoriesExactFileNamesAndStatTimes() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let empty = try await DirectoryScanner.scan(fixture.a, fixture.b) { _ in }
        XCTAssertTrue(empty.a.isEmpty && empty.b.isEmpty)
        try fixture.folder(fixture.a.appending(path: ".hidden/folder"))
        let name = ".hidden/\u{feff}A\nB\t.txt"
        let file = fixture.a.appending(path: name)
        try Data([0xFF, 0, 1]).write(to: file)
        try Data().write(to: fixture.b.appending(path: "Name"))
        try Data().write(to: fixture.a.appending(path: "name"))
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        let snapshot = try await DirectoryScanner.scan(fixture.a, fixture.b) { _ in }
        XCTAssertEqual(snapshot.a.count, 4)
        XCTAssertEqual(snapshot.a[Data(".hidden".utf8)], .directory)
        XCTAssertEqual(snapshot.a[Data(".hidden/folder".utf8)], .directory)
        XCTAssertEqual(snapshot.a[Data(name.utf8)], .file(bytes: 3, seconds: Int64(info.st_mtimespec.tv_sec), nanoseconds: info.st_mtimespec.tv_nsec))
        XCTAssertNotNil(snapshot.a[Data("name".utf8)])
        XCTAssertNotNil(snapshot.b[Data("Name".utf8)])
        XCTAssertNil(snapshot.b[Data("name".utf8)])
        XCTAssertEqual(try Data(contentsOf: file), Data([0xFF, 0, 1]))
    }

    func testDoesNotFollowLinksReadPipesOrDescendIntoPackages() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let folder = fixture.a.appending(path: "ordinary")
        try fixture.folder(folder)
        let original = folder.appending(path: "Note")
        try Data("original".utf8).write(to: original)
        try FileManager.default.linkItem(at: original, to: fixture.a.appending(path: "hard-link"))
        XCTAssertEqual(symlink(".", fixture.a.appending(path: "cycle").path), 0)
        XCTAssertEqual(symlink("missing", fixture.a.appending(path: "broken").path), 0)
        XCTAssertEqual(symlink("ordinary", fixture.a.appending(path: "alias").path), 0)
        XCTAssertEqual(mkfifo(fixture.a.appending(path: "pipe").path, 0o600), 0)
        for name in ["Tool.app", "Kit.BUNDLE", "Notes.rtfd", "Test.framework"] {
            try fixture.folder(fixture.a.appending(path: "\(name)/contents"))
        }
        let snapshot = try await DirectoryScanner.scan(fixture.a, fixture.b) { _ in }
        XCTAssertEqual(snapshot.a.count, 11)
        for name in ["cycle", "broken", "alias"] {
            XCTAssertEqual(snapshot.a[Data(name.utf8)], .skipped("符号链接"))
        }
        for name in ["Tool.app", "Kit.BUNDLE", "Notes.rtfd", "Test.framework"] {
            XCTAssertEqual(snapshot.a[Data(name.utf8)], .skipped("应用或文档包"), name)
            XCTAssertNil(snapshot.a[Data("\(name)/contents".utf8)])
        }
        XCTAssertEqual(snapshot.a[Data("pipe".utf8)], .skipped("特殊文件"))
        XCTAssertEqual(snapshot.a[Data("ordinary/Note".utf8)], snapshot.a[Data("hard-link".utf8)])
    }

    func testOtherVolumesAndCloudPlaceholdersAreSkippedFromMetadataAlone() {
        var info = stat()
        info.st_mode = S_IFDIR
        info.st_dev = 4
        XCTAssertEqual(DirectoryScanner.skippedReason(name: "volume", info: info, device: 3), "其他挂载卷")
        info.st_flags = UInt32(SF_DATALESS)
        XCTAssertEqual(DirectoryScanner.skippedReason(name: "folder", info: info, device: 4), "未下载的占位项")
        info.st_mode = S_IFREG
        XCTAssertEqual(DirectoryScanner.skippedReason(name: "file", info: info, device: 4), "未下载的占位项")
        info.st_flags = 0
        XCTAssertEqual(DirectoryScanner.skippedReason(name: ".file.icloud", info: info, device: 4), "未下载的占位项")
        XCTAssertNil(DirectoryScanner.skippedReason(name: "file.app", info: info, device: 4))
    }

    func testInvalidUTF8DoesNotCollapseToReplacementCharacterOrDropBOM() throws {
        for raw: [UInt8] in [[], [0], [0x2F], [0xFF], [0xC3, 0x28]] {
            XCTAssertThrowsError(try raw.withUnsafeBufferPointer { try DirectoryScanner.validatedName($0, side: .b) })
        }
        for text in ["\u{fffd}", "e\u{301}", "é", "\u{feff}file", " \t\n "] {
            let raw = Array(text.utf8)
            let output = try raw.withUnsafeBufferPointer { try DirectoryScanner.validatedName($0, side: .a) }
            XCTAssertEqual(Array(output.utf8), raw)
        }
    }

    func testRejectsNestedSameRemoteMissingPackageFileAndSymlinkRoots() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let child = fixture.a.appending(path: "child")
        let alias = fixture.base.appending(path: "alias")
        let package = fixture.base.appending(path: "Example.app")
        let plain = fixture.base.appending(path: "file")
        try fixture.folder(child)
        try fixture.folder(package)
        try Data().write(to: plain)
        XCTAssertEqual(symlink("left", alias.path), 0)
        for (left, right) in [(fixture.a, fixture.a), (fixture.a, child), (child, fixture.a)] {
            await rejected(left, right, side: .b, reason: "互相包含")
        }
        for unsafe in [plain, alias, alias.appending(path: "child"), fixture.base.appending(path: "missing")] {
            await rejected(unsafe, fixture.b, side: .a, reason: "无法读取")
        }
        await rejected(fixture.a, package, side: .b, reason: "文档包")
        for remote in ["https://invalid.example/", "file://invalid.example/tmp/example", "file:///tmp/%00name", "file:///tmp/%FF",
                       "file:////tmp/example", "file:///tmp/%2Fother", "file:///tmp/%2e%2e/other", "file:///tmp/name?q=1"] {
            await rejected(fixture.a, try XCTUnwrap(URL(string: remote)), side: .b, reason: "本机")
        }
    }

    func testRootSpellingAndNamesBeginningWithCombiningMarks() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let path = fixture.a.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") {
            let physical = URL(filePath: "/private" + path, directoryHint: .isDirectory)
            await rejected(physical, fixture.a, side: .b, reason: "互相包含")
        }
        let folder = fixture.a.appending(path: "\u{301}日 # %")
        try fixture.folder(folder)
        try Data().write(to: folder.appending(path: "é"))
        let snapshot = try await DirectoryScanner.scan(folder, fixture.b) { _ in }
        XCTAssertEqual(snapshot.a.count, 1)
        await rejected(folder, fixture.b, side: .a, reason: "字节", limits: .init(pathBytes: 1))
    }

    func testEntryPathBytesAndDepthLimitsArePerSideAndNeverPublishPartialTrees() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try Data().write(to: fixture.a.appending(path: "1"))
        try fixture.folder(fixture.b.appending(path: "2"))
        try Data().write(to: fixture.b.appending(path: "2/3"))
        let exact = try await DirectoryScanner.scan(fixture.a, fixture.b, limits: .init(items: 2, depth: 2, pathBytes: 4)) { _ in }
        XCTAssertEqual(exact.b.count, 2)
        await rejected(fixture.a, fixture.b, side: .b, reason: "1 项", limits: .init(items: 1))
        await rejected(fixture.a, fixture.b, side: .b, reason: "1 层", limits: .init(depth: 1))
        await rejected(fixture.a, fixture.b, side: .b, reason: "3 字节", limits: .init(pathBytes: 3))
        let nested = fixture.a.appending(path: Array(repeating: "x", count: 64).joined(separator: "/"))
        try fixture.folder(nested)
        let atBound = try await DirectoryScanner.scan(fixture.a, fixture.b) { _ in }
        XCTAssertEqual(atBound.a.count, 65)
        try Data().write(to: nested.appending(path: "extra"))
        await rejected(fixture.a, fixture.b, side: .a, reason: "64 层")
    }

    func testUnreadableDirectoryStopsTheWholeScan() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let blocked = fixture.b.appending(path: "blocked")
        try fixture.folder(blocked)
        XCTAssertEqual(chmod(blocked.path, 0), 0)
        defer { _ = chmod(blocked.path, 0o700) }
        guard access(blocked.path, R_OK) != 0 else { throw XCTSkip("Current account can read a mode-zero folder") }
        await rejected(fixture.a, fixture.b, side: .b, reason: "权限")
    }

    func testRechecksAnEarlierFileEvenWhenParentTimestampDidNotChange() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.folder(fixture.a.appending(path: "sub"))
        let path = fixture.a.appending(path: "sub/edited").path
        try Data("first".utf8).write(to: URL(fileURLWithPath: path))
        try Data().write(to: fixture.b.appending(path: "other"))
        await rejected(fixture.a, fixture.b, side: .a, reason: "变化") { count in
            if count == 3 { XCTAssertEqual(truncate(path, 2), 0) }
        }
    }

    func testRootReplacementAfterEnumerationFailsIdentityCheck() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let path = fixture.b.path
        let moved = fixture.base.appending(path: "previous").path
        await rejected(fixture.a, fixture.b, side: .b, reason: "变化") { _ in
            XCTAssertEqual(rename(path, moved), 0)
            XCTAssertEqual(mkdir(path, 0o700), 0)
        }
    }

    func testChildReplacedByLinkBetweenPassesIsRejected() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let child = fixture.a.appending(path: "sub")
        try fixture.folder(child)
        let path = child.path
        let moved = fixture.base.appending(path: "previous").path
        await rejected(fixture.a, fixture.b, side: .a, reason: "变化") { count in
            XCTAssertEqual(count, 1)
            XCTAssertEqual(rename(path, moved), 0)
            XCTAssertEqual(symlink(moved, path), 0)
        }
    }

    func testProgressAcrossBothSidesAndCancellationDuringEnumeration() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        for index in 0..<260 {
            try Data().write(to: (index < 100 ? fixture.a : fixture.b).appending(path: "item-\(index)"))
        }
        let updates = Mutex<[Int]>([])
        _ = try await DirectoryScanner.scan(fixture.a, fixture.b) { count in updates.withLock { $0.append(count) } }
        XCTAssertEqual(updates.withLock { $0 }, [128, 256, 260])
        let task = Task {
            try await DirectoryScanner.scan(fixture.a, fixture.b) { count in
                if count == 128 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled scan must not return snapshots")
        } catch is CancellationError { }
    }
}
