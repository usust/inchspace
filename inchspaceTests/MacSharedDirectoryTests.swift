import Darwin
import Foundation
import XCTest
@testable import inchspace

final class MacSharedDirectoryTests: XCTestCase {
    private let files = FileManager.default
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var folder: URL { root.appending(path: "项目 文件", directoryHint: .isDirectory) }

    private func share(writable: Bool = true) throws -> MacSharedDirectory {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { [root] in try? FileManager.default.removeItem(at: root) }
        return try MacSharedDirectory(url: folder, writable: writable)
    }

    func testPrivateDirectoriesMustNotOverlapTheirParentsOrChildrenEvenThroughDataVolumeSpellings() {
        let reserved = "/Users/sample/Library/private"
        for selected in ["/", "/Users/sample", "/Users/sample/Library", "/System/Volumes/Data", reserved,
                         "/System/Volumes/Data/Users/Sample/Library/Private/child"] {
            XCTAssertTrue(MacSharedDirectory.overlaps(selected, reserved), selected)
        }
        for selected in ["/Users/sample/Library/private-other", "/Users/sample/Downloads", "/Users/sample2"] {
            XCTAssertFalse(MacSharedDirectory.overlaps(selected, reserved), selected)
        }
    }

    func testRoundTripGrantAndOperateOnNestedBinaryAndEmptyFiles() throws {
        let grant = try share()
        let target = try JSONDecoder().decode(MacSharedDirectory.self, from: JSONEncoder().encode(grant))
        XCTAssertEqual(target, grant)
        XCTAssertEqual(target.name, "项目 文件")
        let id = target.id
        let path = ["设计 稿"]
        let bytes = Data(UInt8.min...UInt8.max)
        _ = try target.perform(.init(action: .createFolder, shareID: id, name: path[0]))
        _ = try target.perform(.init(action: .upload, shareID: id, path: path, name: "草稿.txt", data: bytes))
        _ = try target.perform(.init(action: .upload, shareID: id, name: "空文件", data: Data()))
        let top = try target.perform(.init(action: .list, shareID: id)).entries
        XCTAssertEqual(top.map(\.name), [path[0], "空文件"])
        let directory = try XCTUnwrap(top.first)
        let empty = try XCTUnwrap(top.last)
        XCTAssertTrue(directory.directory)
        XCTAssertFalse(empty.directory)
        XCTAssertEqual(try target.perform(.init(action: .download, shareID: id, path: [empty.name], revision: empty.revision)).data, Data())
        XCTAssertThrowsError(try target.perform(.init(action: .delete, shareID: id, path: path, revision: directory.revision)))
        let child = try XCTUnwrap(target.perform(.init(action: .list, shareID: id, path: path)).entries.first)
        XCTAssertEqual(child.size, Int64(bytes.count))
        XCTAssertEqual(try target.perform(.init(action: .download, shareID: id, path: path + [child.name], revision: child.revision)).data, bytes)
        _ = try target.perform(.init(action: .rename, shareID: id, path: path + [child.name], name: "定稿.txt", revision: child.revision))
        let renamed = try XCTUnwrap(target.perform(.init(action: .list, shareID: id, path: path)).entries.first)
        XCTAssertEqual(renamed.name, "定稿.txt")
        _ = try target.perform(.init(action: .delete, shareID: id, path: path + [renamed.name], revision: renamed.revision))
        let nowEmpty = try XCTUnwrap(target.perform(.init(action: .list, shareID: id)).entries.first)
        _ = try target.perform(.init(action: .delete, shareID: id, path: path, revision: nowEmpty.revision))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [empty.name])
    }

    func testReadOnlyGrantDeniesAllEditsAndAnotherShareID() throws {
        let grant = try share(writable: false)
        let data = Data("只读".utf8)
        try data.write(to: folder.appending(path: "共享.txt"))
        let entry = try XCTUnwrap(grant.perform(.init(action: .list, shareID: grant.id)).entries.first)
        XCTAssertEqual(try grant.perform(.init(action: .download, shareID: grant.id, path: [entry.name], revision: entry.revision)).data, data)
        XCTAssertThrowsError(try grant.perform(.init(action: .list, shareID: UUID())))
        for request in [MacFileRequest(action: .upload, shareID: grant.id, name: "添加", data: data),
                        .init(action: .createFolder, shareID: grant.id, name: "新建"),
                        .init(action: .rename, shareID: grant.id, path: [entry.name], name: "修改", revision: entry.revision),
                        .init(action: .delete, shareID: grant.id, path: [entry.name], revision: entry.revision)] {
            XCTAssertThrowsError(try grant.perform(request)) { error in
                XCTAssertTrue(error.localizedDescription.contains("仅允许读取"))
            }
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [entry.name])
    }

    func testRejectsTraversalHiddenNamesAndNonRegularItemsAtEveryLevel() throws {
        let grant = try share()
        let data = Data("fixture".utf8)
        let outside = root.appending(path: "外部.txt")
        try data.write(to: outside)
        try files.createSymbolicLink(at: folder.appending(path: "软链接"), withDestinationURL: root)
        try files.linkItem(at: outside, to: folder.appending(path: "硬链接"))
        try data.write(to: folder.appending(path: ".隐藏"))
        let invisible = folder.appending(path: "不可见")
        try data.write(to: invisible)
        XCTAssertEqual(chflags(invisible.path, UInt32(UF_HIDDEN)), 0)
        XCTAssertEqual(mkfifo(folder.appending(path: "管道").path, 0o600), 0)
        XCTAssertTrue(try grant.perform(.init(action: .list, shareID: grant.id)).entries.isEmpty)
        for part in ["", ".", "..", "../外部.txt", "a/b", "/", "a:b", "a\\b", ".隐藏", "a\nb", "a\0b", String(repeating: "a", count: 256)] {
            XCTAssertFalse(MacSharedDirectory.validName(part))
            XCTAssertThrowsError(try grant.perform(.init(action: .createFolder, shareID: grant.id, name: part)))
            XCTAssertThrowsError(try grant.perform(.init(action: .upload, shareID: grant.id, path: [part], name: "新文件", data: data)))
        }
        XCTAssertThrowsError(try grant.perform(.init(action: .list, shareID: grant.id, path: ["软链接"])))
        XCTAssertThrowsError(try grant.perform(.init(action: .upload, shareID: grant.id, path: ["软链接"], name: "新文件", data: data)))
        XCTAssertThrowsError(try grant.perform(.init(action: .delete, shareID: grant.id, path: [], revision: "无效")))
        XCTAssertThrowsError(try MacSharedDirectory(url: folder.appending(path: "软链接"), writable: true))
        XCTAssertFalse(files.fileExists(atPath: root.appending(path: "新文件").path))
        XCTAssertEqual(try Data(contentsOf: outside), data)
    }

    func testReplacedRootDoesNotInheritAnEarlierGrant() throws {
        let grant = try share()
        let original = root.appending(path: "旧目录")
        try files.moveItem(at: folder, to: original)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        for request in [MacFileRequest(action: .list, shareID: grant.id),
                        .init(action: .upload, shareID: grant.id, name: "mutated", data: Data())] {
            XCTAssertThrowsError(try grant.perform(request)) { error in
                XCTAssertTrue(error is MacLinkError)
                XCTAssertFalse(error.localizedDescription.contains(self.root.path))
            }
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: original.path), [])
    }

    func testStaleOrMissingRevisionAndDestinationCollisionsLeaveFilesIntact() throws {
        let grant = try share()
        let old = Data([1, 2, 3]), new = Data([4, 5, 6, 7])
        let file = folder.appending(path: "a.txt")
        try old.write(to: file)
        let entry = try XCTUnwrap(grant.perform(.init(action: .list, shareID: grant.id)).entries.first)
        try new.write(to: file)
        for revision in [entry.revision, nil] {
            for action in [MacFileRequest.Action.download, .rename, .delete] {
                XCTAssertThrowsError(try grant.perform(.init(action: action, shareID: grant.id, path: [entry.name],
                                                            name: action == .rename ? "renamed" : nil, revision: revision)))
            }
        }
        let current = try XCTUnwrap(grant.perform(.init(action: .list, shareID: grant.id)).entries.first)
        let other = folder.appending(path: "b.txt")
        try old.write(to: other)
        XCTAssertThrowsError(try grant.perform(.init(action: .upload, shareID: grant.id, name: current.name, data: old)))
        XCTAssertThrowsError(try grant.perform(.init(action: .rename, shareID: grant.id, path: [current.name], name: "b.txt", revision: current.revision)))
        XCTAssertEqual(try Data(contentsOf: file), new)
        XCTAssertEqual(try Data(contentsOf: other), old)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(), ["a.txt", "b.txt"])
    }

    func testOversizedFilesAreNeverReadOrPublished() throws {
        let grant = try share()
        let large = folder.appending(path: "large")
        XCTAssertTrue(files.createFile(atPath: large.path, contents: nil))
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(MacFileRequest.maxBytes) + 1)
        try handle.close()
        let entry = try XCTUnwrap(grant.perform(.init(action: .list, shareID: grant.id)).entries.first)
        XCTAssertThrowsError(try grant.perform(.init(action: .download, shareID: grant.id, path: [entry.name], revision: entry.revision)))
        XCTAssertThrowsError(try grant.perform(.init(action: .upload, shareID: grant.id, name: "copy", data: Data(count: MacFileRequest.maxBytes + 1))))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [entry.name])
    }
}
