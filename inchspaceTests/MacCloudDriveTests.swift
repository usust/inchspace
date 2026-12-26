import Foundation
import XCTest
@testable import inchspace

@MainActor
final class MacCloudDriveTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let drive: MacCloudDrive
        let account = "local-drive-test"

        init(uploadState: (@Sendable (URL) -> MacCloudUploadState)? = nil, usesCloud: Bool = false) throws {
            root = URL(fileURLWithPath: "/private/tmp/MacCloudDrive-" + UUID().uuidString, isDirectory: true)
            let cloud = root.appending(path: "Drive")
            try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            drive = MacCloudDrive(root: cloud, account: account, privateRoot: root.appending(path: "Private"),
                                  current: { "local-drive-test" }, usesCloud: usesCloud, uploadState: uploadState)
            if usesCloud {
                try FileManager.default.createDirectory(at: root.appending(path: "Private"),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } else {
                try drive.prepare()
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private func write(_ data: Data, _ name: String, in folder: URL, permissions: Int = 0o600) throws -> URL {
        let url = folder.appending(path: name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        return url
    }

    private func age(_ url: URL, seconds: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: url.path)
    }

    func testSnapshotAndStampBindBytesToOpenedInodeAndRejectUnsafeFiles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = try write(Data("abc".utf8), "公告.inchpeer", in: fixture.drive.root)
        let first = try XCTUnwrap(fixture.drive.readSnapshot("公告.inchpeer", limit: 1024))
        XCTAssertEqual(first.data, Data("abc".utf8))
        XCTAssertEqual(first.stamp.owner, geteuid())
        XCTAssertEqual(first.stamp.links, 1)
        XCTAssertFalse(first.stamp.dataless)
        XCTAssertEqual(fixture.drive.fileStamp("公告.inchpeer", limit: 1024), first.stamp)
        XCTAssertNil(try fixture.drive.readSnapshot("公告.inchpeer", limit: 2))

        try Data("xyz".utf8).write(to: file, options: .atomic)
        let replaced = try XCTUnwrap(fixture.drive.readSnapshot("公告.inchpeer", limit: 1024))
        XCTAssertEqual(replaced.data, Data("xyz".utf8))
        XCTAssertNotEqual(replaced.stamp, first.stamp)

        let symbolic = fixture.drive.root.appending(path: "符号链接")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: file)
        XCTAssertNil(try fixture.drive.readSnapshot("符号链接", limit: 1024))
        XCTAssertNil(fixture.drive.fileStamp("符号链接"))

        let hard = fixture.drive.root.appending(path: "硬链接")
        XCTAssertEqual(link(file.path, hard.path), 0)
        XCTAssertNil(try fixture.drive.readSnapshot("公告.inchpeer", limit: 1024))
        XCTAssertNil(fixture.drive.fileStamp("硬链接"))
    }

    func testTemporaryCleanupRequiresOwnedNameShapeAndUnchangedSingleLinkFile() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prefix = MacCloudDrive.temporaryPrefix(for: fixture.account)
        let old: TimeInterval = 3600
        let stale = try write(Data([1]), prefix + UUID().uuidString, in: fixture.drive.root)
        let fresh = try write(Data([2]), prefix + UUID().uuidString, in: fixture.drive.root)
        let lower = try write(Data([3]), prefix + UUID().uuidString.lowercased(), in: fixture.drive.root)
        let wrongSuffix = try write(Data([4]), prefix + UUID().uuidString + ".tmp", in: fixture.drive.root)
        let legacy = try write(Data([5]), "." + UUID().uuidString, in: fixture.drive.root)
        let original = try write(Data([6]), "source", in: fixture.drive.root)
        let hard = fixture.drive.root.appending(path: prefix + UUID().uuidString)
        XCTAssertEqual(link(original.path, hard.path), 0)
        let symbolic = fixture.drive.root.appending(path: prefix + UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: original)
        for url in [stale, lower, wrongSuffix, legacy, hard, original] { try age(url, seconds: old) }

        XCTAssertEqual(fixture.drive.cleanTemporaryFiles(olderThan: 600), [stale.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        for url in [fresh, lower, wrongSuffix, legacy, hard, symbolic, original] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
    }

    func testTransportCleanupAndExpiredRecheckExactOwnerInodeAndNaming() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let localID = String(repeating: "a1", count: 32)
        let id = UUID().uuidString
        let old: TimeInterval = 3600
        let request = try write(Data([1]), localID + "_" + id + ".inchreq", in: fixture.drive.root)
        let response = try write(Data([2]), localID + "_" + id + ".inchres", in: fixture.drive.root)
        let query = try write(Data([3]), localID + "_" + id + ".inchqry", in: fixture.drive.root)
        let status = try write(Data([4]), localID + "_" + id + ".inchsts", in: fixture.drive.root)
        let fresh = try write(Data([5]), localID + "_" + UUID().uuidString + ".inchreq", in: fixture.drive.root)
        let wrongTarget = try write(Data([6]), String(repeating: "b2", count: 32) + "_" + id + ".inchreq",
                                    in: fixture.drive.root)
        let lowerID = "ABCDEF01-2345-4678-9ABC-DEF012345678"
        let lower = try write(Data([7]), localID + "_" + lowerID.lowercased() + ".inchreq", in: fixture.drive.root)
        let placeholder = try write(Data([8]), "." + localID + "_" + id + ".inchreq.icloud", in: fixture.drive.root)
        let hardSource = try write(Data([9]), "hard-source", in: fixture.drive.root)
        let hard = fixture.drive.root.appending(path: localID + "_" + UUID().uuidString + ".inchreq")
        XCTAssertEqual(link(hardSource.path, hard.path), 0)
        let symbolic = fixture.drive.root.appending(path: localID + "_" + UUID().uuidString + ".inchres")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: hardSource)
        for url in [request, response, query, status, wrongTarget, lower, placeholder, hard, hardSource] {
            try age(url, seconds: old)
        }

        let removed = Set(fixture.drive.cleanExpiredTransportFiles(localID: localID, olderThan: 600))
        XCTAssertEqual(removed, Set([request, response, query, status].map(\.lastPathComponent)))
        for url in [fresh, wrongTarget, lower, placeholder, hard, symbolic, hardSource] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
        XCTAssertFalse(fixture.drive.expired(fresh.lastPathComponent, at: Date()))
        XCTAssertFalse(fixture.drive.expired(symbolic.lastPathComponent, at: Date()))
        XCTAssertFalse(fixture.drive.expired(hard.lastPathComponent, at: Date()))

        let peerID = String(repeating: "c3", count: 32)
        let announcement = try write(Data([10]), peerID + ".inchpeer", in: fixture.drive.root)
        try age(announcement, seconds: 31 * 86400)
        let verified = try XCTUnwrap(fixture.drive.fileStamp(announcement.lastPathComponent))
        try Data([11]).write(to: announcement)
        XCTAssertFalse(fixture.drive.removeExpiredAnnouncement(announcement.lastPathComponent, verified: verified))
        XCTAssertTrue(FileManager.default.fileExists(atPath: announcement.path))

        try age(announcement, seconds: 31 * 86400)
        let stable = try XCTUnwrap(fixture.drive.fileStamp(announcement.lastPathComponent))
        XCTAssertFalse(fixture.drive.removeExpiredAnnouncement("invalid.inchpeer", verified: stable))
        XCTAssertTrue(fixture.drive.removeExpiredAnnouncement(announcement.lastPathComponent, verified: stable))
        XCTAssertFalse(FileManager.default.fileExists(atPath: announcement.path))
    }

    func testStructuredSyncHealthUsesStableMessagesAndKeepsLocalDriveSilent() throws {
        let local = try Fixture()
        defer { local.remove() }
        let checked = Date()
        XCTAssertEqual(local.drive.uploadStatus(for: "A.inchpeer", at: checked).state, .unavailable)
        XCTAssertNil(local.drive.syncNotice(for: "A.inchpeer"))

        let cloud = try Fixture(uploadState: { url in
            switch url.lastPathComponent {
            case "waiting.inchpeer": .waiting
            case "uploaded.inchpeer": .uploaded
            case "failed.inchpeer": .failed
            default: .unknown
            }
        }, usesCloud: true)
        defer { cloud.remove() }
        for name in ["waiting.inchpeer", "uploaded.inchpeer", "failed.inchpeer", "unknown.inchpeer"] {
            _ = try write(Data([1]), name, in: cloud.drive.root)
        }
        XCTAssertEqual(cloud.drive.uploadStatus(for: "waiting.inchpeer", at: checked).state, .waiting)
        XCTAssertEqual(cloud.drive.syncNotice(for: "waiting.inchpeer"), "本机信息正在等待 iCloud 云盘上传。")
        XCTAssertEqual(cloud.drive.uploadStatus(for: "uploaded.inchpeer", at: checked).state, .uploaded)
        XCTAssertNil(cloud.drive.syncNotice(for: "uploaded.inchpeer"))
        XCTAssertEqual(cloud.drive.uploadStatus(for: "failed.inchpeer", at: checked).state, .failed)
        XCTAssertEqual(cloud.drive.syncNotice(for: "failed.inchpeer"), "iCloud 上传失败，请检查网络和云盘可用空间。")
        XCTAssertEqual(cloud.drive.uploadStatus(for: "unknown.inchpeer", at: checked).state, .unknown)
        XCTAssertEqual(cloud.drive.syncNotice(for: "unknown.inchpeer"), "暂时无法读取 iCloud 云盘同步状态。")
        XCTAssertEqual(cloud.drive.syncState(for: "uploaded.inchpeer", at: checked), .uploaded)
        XCTAssertNotNil(cloud.drive.uploadStatus(for: "uploaded.inchpeer", at: checked).lastPublished)
    }
}
