import AppKit
import XCTest
@testable import inchspace

@MainActor final class MacCloudBrowserTests: XCTestCase {
    private let shared = MacCloudShare(id: UUID(), name: "共享设计", writable: true)
    private let folder = MacFileEntry(name: "草稿", directory: true, size: 0, modified: .now, revision: "folder-1")
    private let file = MacFileEntry(name: "定稿.txt", directory: false, size: 3, modified: .now, revision: "file-1")
    private let bytes = Data([0, 22, 255])

    private func wait(until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            guard .now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testBrowseAndChangeUsesRelativeComponentsAndRevisionThenRefreshes() async throws {
        let root = try temporaryDirectory()
        let source = root.appending(path: "本机文件.bin")
        try bytes.write(to: source)
        let directory = try MacSharedDirectory(url: root, writable: true)
        let share = MacCloudShare(id: directory.id, name: directory.name, writable: true)
        var requests = [MacFileRequest]()
        let model = MacCloudBrowserModel(share: share) { request in
            requests.append(request)
            return try directory.perform(request)
        }
        model.refresh()
        try await wait { !model.busy }
        XCTAssertNil(model.error)
        model.createFolder("项目文档")
        try await wait { !model.busy }
        XCTAssertEqual(model.entries.map(\.name), ["项目文档", source.lastPathComponent])
        model.open(try XCTUnwrap(model.entries.first))
        try await wait { !model.busy }
        XCTAssertEqual(model.path, ["项目文档"])
        model.upload(source)
        try await wait { !model.busy }
        let original = try XCTUnwrap(model.entries.first)
        model.rename(original, to: "存档.bin")
        try await wait { !model.busy }
        let renamed = try XCTUnwrap(model.entries.first)
        XCTAssertEqual(renamed.name, "存档.bin")
        let destination = root.appending(path: "副本.bin")
        model.download(renamed, to: destination)
        try await wait { !model.busy }
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        model.delete(renamed)
        try await wait { !model.busy }
        XCTAssertTrue(model.entries.isEmpty)
        model.up()
        try await wait { !model.busy }
        XCTAssertTrue(model.path.isEmpty)
        XCTAssertNil(model.error)
        XCTAssertTrue(requests.allSatisfy { $0.shareID == share.id })
        XCTAssertEqual(requests.map(\.action), [.list, .createFolder, .list, .list, .upload, .list, .rename, .list, .download, .delete, .list, .list])
        let upload = try XCTUnwrap(requests.first { $0.action == .upload })
        XCTAssertNotNil(upload.operationID)
        XCTAssertEqual(upload, .init(action: .upload, shareID: share.id, path: ["项目文档"],
                                     name: source.lastPathComponent, data: bytes, operationID: upload.operationID))
        XCTAssertEqual(requests.first { $0.action == .rename }?.revision, original.revision)
        for request in requests where request.action == .download || request.action == .delete {
            XCTAssertEqual(request.path, ["项目文档", renamed.name])
            XCTAssertEqual(request.revision, renamed.revision)
        }
    }

    func testReadOnlyDisablesMutationsAndStillAllowsDownloads() async throws {
        let share = MacCloudShare(id: shared.id, name: shared.name, writable: false)
        let destination = try temporaryDirectory().appending(path: "副本.bin")
        var calls = [MacFileRequest.Action]()
        let model = MacCloudBrowserModel(share: share) { request in
            calls.append(request.action)
            if request.action == .download { return MacFileReply(data: self.bytes) }
            return MacFileReply(entries: [self.file])
        }
        model.refresh()
        try await wait { !model.busy }
        XCTAssertFalse(model.canWrite)
        model.createFolder("子目录")
        model.rename(file, to: "新名称")
        model.delete(file)
        model.upload(destination)
        XCTAssertFalse(model.busy)
        model.download(file, to: destination)
        try await wait { !model.busy }
        XCTAssertEqual(calls, [.list, .download])
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testNoAutomaticRewriteAfterLostReplyOrStaleEntry() async throws {
        var calls = [MacFileRequest.Action]()
        let model = MacCloudBrowserModel(share: shared) { request in
            calls.append(request.action)
            if request.action == .delete { throw MacLinkError("连接超时。") }
            return MacFileReply(entries: [self.file])
        }
        model.refresh()
        try await wait { !model.busy }
        model.delete(folder)
        XCTAssertFalse(model.busy)
        model.delete(file)
        model.delete(file)
        try await wait { !model.busy }
        XCTAssertTrue(model.error?.contains("刷新目录") == true)
        XCTAssertFalse(model.hasListing)
        model.delete(file)
        XCTAssertEqual(calls, [.list, .delete])
        model.refresh()
        try await wait { !model.busy }
        XCTAssertEqual(calls, [.list, .delete, .list])
        XCTAssertNil(model.error)
    }

    func testNotExecutedRetriesOnceWithSameOperationAndUnknownRequiresRefresh() async throws {
        var retries = 0
        var operationIDs = [UUID?]()
        let retried = MacCloudBrowserModel(share: shared) { request in
            if request.action == .list { return MacFileReply(entries: [self.file]) }
            operationIDs.append(request.operationID)
            retries += 1
            if retries == 1 { throw MacLinkError("可以安全重试。", code: .operationNotExecuted) }
            return MacFileReply()
        }
        retried.refresh()
        try await wait { !retried.busy }
        retried.delete(file)
        try await wait { !retried.busy }
        XCTAssertNil(retried.error)
        XCTAssertEqual(retries, 2)
        XCTAssertNotNil(operationIDs[0])
        XCTAssertEqual(operationIDs[0], operationIDs[1])

        var attempts = 0
        let uncertain = MacCloudBrowserModel(share: shared) { request in
            if request.action == .list { return MacFileReply(entries: [self.file]) }
            attempts += 1
            throw MacLinkError("未能确认操作是否已执行。", code: .operationUnknown)
        }
        uncertain.refresh()
        try await wait { !uncertain.busy }
        uncertain.delete(file)
        try await wait { !uncertain.busy }
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(uncertain.error?.contains("刷新目录核对结果") == true)
        XCTAssertFalse(uncertain.hasListing)
    }

    func testResumedUploadUsesReportedProgressWithoutRepeatingCommittedChunks() async throws {
        let root = try temporaryDirectory()
        let source = root.appending(path: "大文件.bin")
        let total = MacFileRequest.maxBytes + 1
        FileManager.default.createFile(atPath: source.path, contents: nil)
        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: UInt64(total))
        try file.close()
        let saved = MacFileEntry(name: source.lastPathComponent, directory: false, size: Int64(total),
                                 modified: .now, revision: "saved")
        var lists = 0, probes = 0, wrote = false
        var operationIDs = [UUID?](), offsets = [Int64]()
        let model = MacCloudBrowserModel(share: shared) { request in
            if request.action == .list {
                lists += 1
                return MacFileReply(entries: lists == 1 ? [] : [saved])
            }
            operationIDs.append(request.operationID)
            guard let chunk = request.chunk else { throw MacLinkError("缺少分块信息。") }
            if request.data == nil {
                probes += 1
                if probes == 1 { throw MacLinkError("可以安全重试。", code: .operationNotExecuted) }
                return MacFileReply(received: chunk.offset + Int64(MacFileChunk.bytes))
            }
            if !wrote {
                wrote = true
                XCTAssertEqual(chunk.offset, Int64(MacFileChunk.bytes))
            }
            offsets.append(chunk.offset)
            return MacFileReply(received: chunk.offset + Int64(try XCTUnwrap(request.data).count))
        }
        model.refresh()
        try await wait { !model.busy }
        model.upload(source)
        try await wait { !model.busy }
        XCTAssertNil(model.error)
        XCTAssertTrue(wrote)
        XCTAssertNil(offsets.first { $0 == 0 })
        var expected: [Int64] = []
        var offset = Int64(MacFileChunk.bytes)
        while offset < total {
            expected.append(offset)
            offset += Int64(MacFileChunk.bytes)
        }
        XCTAssertEqual(offsets, expected)
        XCTAssertEqual(operationIDs.count, offsets.count + 2)
        XCTAssertEqual(Set(operationIDs.compactMap { $0 }).count, 1)
        XCTAssertEqual(model.entries, [saved])
    }

    func testRejectsUnsafeAndDuplicateEntriesAndNamesWithoutSendingWrites() async throws {
        for name in ["", "../other", "a/b", "a:b", ".hidden", "two\nlines", file.name] {
            let bad = MacFileEntry(name: name, directory: false, size: 0, modified: .now, revision: "remote")
            var reads = 0
            let model = MacCloudBrowserModel(share: shared) { request in
                XCTAssertEqual(request.action, .list)
                reads += 1
                return MacFileReply(entries: reads == 1 ? [self.file, bad] : [self.file])
            }
            model.refresh()
            try await wait { !model.busy }
            XCTAssertNotNil(model.error, name)
            XCTAssertFalse(model.canWrite)
            XCTAssertTrue(model.entries.isEmpty)
            model.refresh()
            try await wait { !model.busy }
            model.createFolder(name)
            try await wait { !model.busy }
            XCTAssertNotNil(model.error, name)
            XCTAssertEqual(reads, 2)
        }
    }

    func testInvalidDownloadSizeAndPreexistingOrNewDestinationNeverOverwrite() async throws {
        let root = try temporaryDirectory()
        let destination = root.appending(path: "副本.bin")
        var downloads = 0
        let model = MacCloudBrowserModel(share: shared) { request in
            if request.action == .list { return MacFileReply(entries: [self.file]) }
            downloads += 1
            if downloads == 1 { return MacFileReply(data: Data()) }
            try Data("new file".utf8).write(to: destination)
            return MacFileReply(data: self.bytes)
        }
        model.refresh()
        try await wait { !model.busy }
        model.download(file, to: destination)
        try await wait { !model.busy }
        XCTAssertNotNil(model.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        for _ in 0..<2 {
            model.download(file, to: destination)
            try await wait { !model.busy }
            XCTAssertNotNil(model.error)
            XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "new file")
        }
        XCTAssertEqual(downloads, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [destination.lastPathComponent])
    }

    func testClosePreventsPublicationOfLateDownload() async throws {
        let destination = try temporaryDirectory().appending(path: "下载.bin")
        var pending: CheckedContinuation<MacFileReply, Never>?
        let model = MacCloudBrowserModel(share: shared) { request in
            if request.action == .list { return MacFileReply(entries: [self.file]) }
            return await withCheckedContinuation { pending = $0 }
        }
        model.refresh()
        try await wait { !model.busy }
        model.download(file, to: destination)
        try await wait { pending != nil }
        model.close()
        pending?.resume(returning: MacFileReply(data: bytes))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBrowserSheetReflectsReadOnlyAndWritableSharesWithoutContactingDevices() async throws {
        for writable in [true, false] {
            let share = MacCloudShare(id: shared.id, name: shared.name, writable: writable)
            let browser = MacCloudBrowser(peerName: "书房的 Mac", share: share) { request in
                XCTAssertEqual(request, MacFileRequest(action: .list, shareID: share.id))
                return MacFileReply(entries: [self.folder, self.file])
            }
            let panel = try ReviewPanelTestHost(browser, width: 720, height: 532)
            defer { panel.close() }
            let text = try await panel.waitFor("2 个项目")
            XCTAssertTrue(text.contains(share.name))
            XCTAssertTrue(text.contains("书房的 Mac"))
            XCTAssertEqual(panel.buttonEnabled("下载到本机…"), false)
            XCTAssertEqual(panel.buttonEnabled("关闭"), true)
            XCTAssertEqual(panel.buttonEnabled("新建文件夹…"), writable ? true : nil)
            XCTAssertEqual(panel.buttonEnabled("上传…"), writable ? true : nil)
            XCTAssertEqual(panel.buttonEnabled("删除…"), writable ? false : nil)
            XCTAssertLessThanOrEqual(panel.view.bounds.width, 720)
            XCTAssertLessThanOrEqual(panel.view.bounds.height, 532)
        }
    }
}
