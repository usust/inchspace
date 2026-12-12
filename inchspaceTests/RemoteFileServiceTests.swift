import Foundation
import Testing
@testable import inchspace

struct RemoteFileServiceTests {
    @Test func undoTrashUsesReturnedLocationAndNeverOverwrites() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let trash = root.appendingPathComponent("trash")
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        let original = root.appendingPathComponent("report.txt")
        let moved = trash.appendingPathComponent("report 2.txt")
        try Data("original".utf8).write(to: original)
        let files = LocalFileService()
        let receipt = try files.moveToTrash(files.item(at: original)) { url in
            try manager.moveItem(at: url, to: moved)
            return moved
        }
        #expect(receipt.trashed == moved)
        try Data("replacement".utf8).write(to: original)
        #expect(throws: (any Error).self) { try files.restore(receipt) }
        #expect(try String(contentsOf: original, encoding: .utf8) == "replacement")
        try manager.removeItem(at: original)
        let elsewhere = root.appendingPathComponent("elsewhere")
        try manager.moveItem(at: moved, to: elsewhere)
        try Data("different".utf8).write(to: moved)
        #expect(throws: (any Error).self) { try files.restore(receipt) }
        #expect(!manager.fileExists(atPath: original.path))
        try manager.removeItem(at: moved)
        try manager.moveItem(at: elsewhere, to: moved)
        try files.restore(receipt)
        #expect(try String(contentsOf: original, encoding: .utf8) == "original")
        #expect(!manager.fileExists(atPath: moved.path))
    }

    @Test func fileSymbolsFollowKindBeforeExtension() {
        let examples = ["image.JPG": "photo", "clip.mp4": "film", "sound.mp3": "music.note", "notes.txt": "doc.text", "source.swift": "chevron.left.forwardslash.chevron.right", "data.csv": "tablecells", "disk.dmg": "externaldrive", "archive.tar.gz": "doc.zipper", "slides.key": "rectangle.on.rectangle", "invoice.pdf": "doc.richtext", "x.unregisteredfixture": "doc"]
        for (name, symbol) in examples { #expect(FileItem(name: name, path: name, kind: .file).symbol == symbol) }
        #expect(FileItem(name: "folder.png", path: "/folder.png", kind: .directory).symbol == "folder.fill")
        #expect(FileItem(name: "link.pdf", path: "/link.pdf", kind: .symbolicLink).symbol == "link")
    }

    @Test func acceptsOnlyASinglePublicKeyAndPreservesItsBytes() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appending(path: "test key")
        let generated = try await OpenSSHProcess.run(executable: "/usr/bin/ssh-keygen", arguments: ["-q", "-t", "ed25519", "-N", "", "-C", "测试 key", "-f", key.path])
        try #require(generated.status == 0)
        let publicKey = key.appendingPathExtension("pub")
        let original = try Data(contentsOf: publicKey)
        let service = LocalFileService()
        #expect(try await service.readSSHPublicKey(at: publicKey) == original)
        let invalidFiles = [try Data(contentsOf: key), original + original, Data("ssh-ed25519 AAAA\n".utf8)]
        for contents in invalidFiles {
            try contents.write(to: publicKey)
            await #expect(throws: RemoteFileError.self) { try await service.readSSHPublicKey(at: publicKey) }
        }
    }

    @Test func readsDroppedFilesOutsideCurrentDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = [root.appending(path: "中文 file.py"), root.appending(path: "second.py")]
        for url in urls { try Data("hello".utf8).write(to: url) }
        let service = LocalFileService()
        let items = try urls.map { try service.item(at: $0) }
        #expect(items.map(\.name) == ["中文 file.py", "second.py"])
        #expect(items.allSatisfy { $0.kind == .file && $0.size == 5 })
        #expect(try service.item(at: root).kind == .directory)
        #expect(throws: (any Error).self) { try service.item(at: URL(string: "https://example.com/file")!) }
        #expect(throws: (any Error).self) { try service.item(at: root.appending(path: "missing")) }
    }

    @Test @MainActor func queuesConflictsUntilEachSheetDismisses() {
        let model = RemoteFileViewModel()
        let conflicts = (1...3).map { index in
            PendingTransferConflict(direction: .upload, item: FileItem(name: "file\(index)", path: "/local/file\(index)", kind: .file), destination: "/remote/file\(index)", existingSize: 1)
        }
        conflicts.forEach { model.queueConflict($0) }
        #expect(model.pendingConflict?.id == conflicts[0].id)
        model.resolveConflict(.cancel)
        #expect(model.pendingConflict == nil)
        model.conflictSheetDismissed()
        #expect(model.pendingConflict?.id == conflicts[1].id)
        // Closing the sheet without a choice also skips only the current item.
        model.pendingConflict = nil
        model.conflictSheetDismissed()
        #expect(model.pendingConflict?.id == conflicts[2].id)
        model.resolveConflict(.cancel)
        model.conflictSheetDismissed()
        #expect(model.pendingConflict == nil)
    }

    @Test @MainActor func conflictArrivingDuringDismissalWaitsForSheet() {
        let model = RemoteFileViewModel()
        let first = PendingTransferConflict(direction: .upload, item: FileItem(name: "first", path: "/first", kind: .file), destination: "/remote/first", existingSize: 1)
        let second = PendingTransferConflict(direction: .upload, item: FileItem(name: "second", path: "/second", kind: .file), destination: "/remote/second", existingSize: 1)
        model.queueConflict(first)
        model.resolveConflict(.cancel)
        model.queueConflict(second)
        #expect(model.pendingConflict == nil)
        model.conflictSheetDismissed()
        #expect(model.pendingConflict?.id == second.id)
    }

    @Test @MainActor func disconnectClearsConflictsAndRejectsStaleDrops() {
        let model = RemoteFileViewModel()
        let generation = model.connectionGeneration
        let conflict = PendingTransferConflict(direction: .upload, item: FileItem(name: "file", path: "/file", kind: .file), destination: "/remote/file", existingSize: 1)
        model.queueConflict(conflict)
        model.queueConflict(conflict)
        model.disconnect()
        model.conflictSheetDismissed()
        #expect(model.pendingConflict == nil)
        #expect(model.connectionGeneration != generation)
        model.connectionState = .connected
        model.uploadURLs([URL(string: "https://example.com/file")!], to: "/remote", generation: generation)
        #expect(model.presentedError == nil)
        model.queueConflict(conflict)
        #expect(model.pendingConflict?.id == conflict.id)
    }

    @Test func parsesOpenSSHListingWithUnknownLinkCountAndAbsolutePaths() {
        let directory = RemoteFileService.parseListingLine(
            "drwxr-xr-x    ? root     root         4096 Aug 15 22:42 /home",
            parent: "/"
        )
        #expect(directory?.name == "home")
        #expect(directory?.path == "/home")
        #expect(directory?.kind == .directory)
        #expect(directory?.size == 4096)
        #expect(directory?.modifiedAt != nil)

        let file = RemoteFileService.parseListingLine(
            "-rw-r--r--    1 dok      dok          123 Feb 10  2026 /home/dok/a file.txt",
            parent: "/home/dok"
        )
        #expect(file?.name == "a file.txt")
        #expect(file?.path == "/home/dok/a file.txt")
        #expect(file?.kind == .file)
        #expect(file?.size == 123)

        let link = RemoteFileService.parseListingLine(
            "lrwxrwxrwx    ? root     root            7 Apr 22  2024 /bin",
            parent: "/"
        )
        #expect(link?.name == "bin")
        #expect(link?.path == "/bin")
        #expect(link?.kind == .symbolicLink)
    }
}
