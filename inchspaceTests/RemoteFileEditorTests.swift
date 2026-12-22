import Foundation
import Testing
@testable import inchspace

@MainActor
final class RemoteFileEditorTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var remote: URL { root.appending(path: "服务器/启动 脚本.sh") }
    private let server = Server(name: "Local test", host: "example.invalid", user: "user", credentialID: UUID())
    private let generation = UUID()
    private var current = true
    private var opened: [URL] = []
    private var uploads = 0
    private var beforeBatch: ((String) throws -> Void)?
    private lazy var editor = RemoteFileEditor(root: root.appending(path: "copies")) { [weak self] url in
        self?.opened.append(url)
    }
    private lazy var service = RemoteFileService { [weak self] commands, token in
        try self?.beforeBatch?(commands)
        return try await OpenSSHProcess.run(
            executable: "/usr/bin/sftp", arguments: ["-q", "-b", "-", "-D", "/usr/libexec/sftp-server"],
            input: Data(commands.utf8), environment: RemoteFileService.sftpEnvironment, cancellation: token
        )
    }

    init() throws {
        try FileManager.default.createDirectory(at: remote.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: remote)
        try FileManager.default.setAttributes([.posixPermissions: 0o754], ofItemAtPath: remote.path)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    @Test func workingCopyIsPrivateAndRequiresExplicitUploadEvenAfterReopening() async throws {
        let document = try await open()
        #expect(opened == [document.url])
        #expect(document.url.pathExtension == "txt")
        #expect(try mode(document.url) == 0o600)
        #expect(try mode(document.url.deletingLastPathComponent()) == 0o700)
        #expect(!editor.hasPendingChanges)
        try await save("first", to: document)
        editor.postpone(document)
        #expect(document.deferred && editor.hasPendingChanges)
        let reopened = try await open()
        #expect(reopened.id == document.id)
        #expect(try Data(contentsOf: document.url) == Data("first".utf8))
        #expect(try Data(contentsOf: remote) == Data("original".utf8))
        try await save("second", to: document)
        #expect(!document.deferred && document.canUpload)

        editor.upload(document)
        await document.task?.value
        #expect(uploads == 1)
        #expect(try Data(contentsOf: remote) == Data("second".utf8))
        #expect(try mode(remote) == 0o754)
        #expect(!editor.hasPendingChanges && !editor.hasActiveTransfers)
        #expect(try FileManager.default.contentsOfDirectory(atPath: document.url.deletingLastPathComponent().path) == [document.url.lastPathComponent])
    }

    @Test func monitorNoticesAnAtomicSaveWithoutAViewOrManualRefresh() async throws {
        let document = try await open()
        defer { editor.finish(document) }
        try Data("background save".utf8).write(to: document.url, options: .atomic)
        for _ in 0..<80 {
            if editor.hasPendingChanges { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(editor.hasPendingChanges && document.canUpload)
        #expect(uploads == 0)
        #expect(try Data(contentsOf: remote) == Data("original".utf8))
    }

    @Test func anotherSaveDuringUploadIsLeftPendingForTheNextConfirmation() async throws {
        let document = try await open()
        try await save("approved", to: document)
        beforeBatch = { commands in
            if commands.hasPrefix("put ") { try Data("later".utf8).write(to: document.url, options: .atomic) }
        }
        editor.upload(document)
        await document.task?.value
        #expect(try Data(contentsOf: remote) == Data("approved".utf8))
        #expect(try Data(contentsOf: document.url) == Data("later".utf8))
        #expect(editor.hasPendingChanges && document.canUpload)

        beforeBatch = nil
        editor.upload(document)
        await document.task?.value
        #expect(try Data(contentsOf: remote) == Data("later".utf8))
        #expect(uploads == 2)
        #expect(!editor.hasPendingChanges)
    }

    @Test func matchingRemoteMetadataCannotHideAContentConflict() async throws {
        let document = try await open()
        try await save("local edit", to: document)
        let date = try #require(document.item.modifiedAt)
        try Data("conflict".utf8).write(to: remote)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: remote.path)
        #expect(try await service.existingItem(at: remote.path) == document.item)

        editor.upload(document)
        await document.task?.value
        #expect(uploads == 0)
        #expect(document.message != nil && editor.hasPendingChanges)
        #expect(try Data(contentsOf: remote) == Data("conflict".utf8))
        #expect(try Data(contentsOf: document.url) == Data("local edit".utf8))
        #expect(editor.review?.remote == Data("conflict".utf8))
    }

    @Test(arguments: [false, true]) func anotherEditorPublishingIdenticalBytesResolvesWithoutRenaming(duringUpload: Bool) async throws {
        let document = try await open()
        let bytes = Data("already merged".utf8)
        try await save("already merged", to: document)
        if duringUpload {
            beforeBatch = { [remote] commands in
                if commands.hasPrefix("put ") { try bytes.write(to: remote) }
                #expect(!commands.hasPrefix("rename "))
            }
        } else { try bytes.write(to: remote) }
        editor.upload(document)
        await document.task?.value
        #expect(document.matchedServer && !document.pending && !document.uploaded)
        #expect(uploads == 0 && !editor.hasPendingChanges && editor.review == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: remote.deletingLastPathComponent().path) == [remote.lastPathComponent])
        beforeBatch = nil
        try await save("next", to: document)
        editor.upload(document)
        await document.task?.value
        #expect(uploads == 1 && !document.pending && !document.matchedServer)
        #expect(try Data(contentsOf: remote) == Data("next".utf8))
    }

    @Test func localSaveDuringAReviewedReplacementStopsTheFinalRename() async throws {
        let document = try await open()
        try await save("local", to: document)
        try Data("changed remotely".utf8).write(to: remote)
        editor.upload(document)
        await document.task?.value
        let comparison = try #require(editor.review)
        beforeBatch = { commands in
            if commands.hasPrefix("put ") { try Data("newer local".utf8).write(to: document.url, options: .atomic) }
        }
        editor.replaceAfterReview(comparison)
        await document.task?.value
        #expect(uploads == 0 && editor.hasPendingChanges && document.canUpload)
        #expect(!editor.canReplace(comparison) && editor.review == nil)
        #expect(try Data(contentsOf: remote) == Data("changed remotely".utf8))
        #expect(try Data(contentsOf: document.url) == Data("newer local".utf8))
    }

    @Test func reviewCanKeepBothAndSaveACopyWithoutPublishingOrOverwriting() async throws {
        let document = try await open()
        try await save("local version", to: document)
        try Data("remote edit".utf8).write(to: remote)
        editor.upload(document)
        await document.task?.value
        let comparison = try #require(editor.review)
        #expect(editor.canReplace(comparison))
        let preserved = try editor.keepBoth(comparison)
        #expect(try Data(contentsOf: preserved) == Data("remote edit".utf8))
        #expect(try mode(preserved) == 0o600)
        #expect(throws: (any Error).self) { try editor.saveCopy(comparison, remote: false, to: preserved) }
        let saved = root.appending(path: "saved.txt")
        try editor.saveCopy(comparison, remote: false, to: saved)
        #expect(try Data(contentsOf: saved) == Data("local version".utf8))
        #expect(try Data(contentsOf: remote) == Data("remote edit".utf8))
        #expect(uploads == 0 && document.pending)
    }

    @Test func aNewServerSaveDuringReviewOrStagingRequiresAnotherExplicitConfirmation() async throws {
        let document = try await open()
        try await save("new contents", to: document)
        try Data("remote 1".utf8).write(to: remote)
        editor.upload(document)
        await document.task?.value
        let first = try #require(editor.review)
        try Data("remote 2".utf8).write(to: remote)
        editor.replaceAfterReview(first)
        await document.task?.value
        let second = try #require(editor.review)
        #expect(first.id != second.id && uploads == 0)
        #expect(!editor.canReplace(first) && editor.canReplace(second))
        beforeBatch = { [remote] commands in
            if commands.hasPrefix("put ") { try Data("remote 3".utf8).write(to: remote) }
        }
        editor.replaceAfterReview(second)
        await document.task?.value
        let third = try #require(editor.review)
        #expect(second.id != third.id && uploads == 0)
        #expect(try Data(contentsOf: remote) == Data("remote 3".utf8))
        beforeBatch = nil
        editor.replaceAfterReview(third)
        await document.task?.value
        #expect(uploads == 1 && !document.pending && editor.review == nil)
        #expect(try Data(contentsOf: remote) == Data("new contents".utf8))
    }

    @Test func localSaveInvalidatesAnOpenComparisonAndRejectsStaleConfirmation() async throws {
        let document = try await open()
        try await save("local", to: document)
        try Data("remote update".utf8).write(to: remote)
        editor.upload(document)
        await document.task?.value
        let comparison = try #require(editor.review)
        try await save("newer local", to: document)
        #expect(!editor.canReplace(comparison) && editor.review == nil)
        editor.replaceAfterReview(comparison)
        #expect(document.task == nil && uploads == 0)
        #expect(try Data(contentsOf: remote) == Data("remote update".utf8))
    }

    @Test func staleConfigurationPreventsPublicationAndDisconnectRetainsTheCopy() async throws {
        let document = try await open()
        try await save("private change", to: document)
        beforeBatch = { [weak self] commands in
            if commands.hasPrefix("put ") { self?.current = false }
        }
        editor.upload(document)
        await document.task?.value
        #expect(!document.canUpload && editor.hasPendingChanges)
        #expect(uploads == 0)
        #expect(try Data(contentsOf: remote) == Data("original".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: remote.deletingLastPathComponent().path) == [remote.lastPathComponent])

        editor.disconnect()
        current = true
        editor.upload(document)
        #expect(document.task == nil && document.disconnected)
        #expect(editor.hasPendingChanges)
        editor.finish(document)
        #expect(try Data(contentsOf: document.url) == Data("private change".utf8))
    }

    @Test func disconnectDuringVerificationCancelsTheJobAndKeepsBothVersions() async throws {
        let document = try await open()
        try await save("draft", to: document)
        beforeBatch = { [weak self] commands in
            if commands.hasPrefix("get "), let self {
                #expect(self.editor.hasActiveTransfers)
                #expect(self.editor.disconnect().count == 1)
            }
        }
        editor.upload(document)
        await document.task?.value
        #expect(document.disconnected && editor.hasPendingChanges)
        #expect(!editor.hasActiveTransfers)
        #expect(try Data(contentsOf: remote) == Data("original".utf8))
        #expect(try Data(contentsOf: document.url) == Data("draft".utf8))
    }

    @Test func localReplacementWithASymlinkIsNeverUploaded() async throws {
        let document = try await open()
        try await save("draft", to: document)
        let other = root.appending(path: "other.txt")
        try Data("unrelated".utf8).write(to: other)
        try FileManager.default.removeItem(at: document.url)
        try FileManager.default.createSymbolicLink(at: document.url, withDestinationURL: other)

        // Replace the copy between the prompt and the next poll.
        editor.upload(document)
        await document.task?.value
        #expect(!document.canUpload && document.message != nil)
        #expect(uploads == 0)
        #expect(try Data(contentsOf: remote) == Data("original".utf8))
        #expect(try Data(contentsOf: other) == Data("unrelated".utf8))
    }

    @Test func binaryDisguisedAsTextAndNonRegularFilesNeverReachTheEditor() async throws {
        try Data([65, 0, 66]).write(to: remote)
        let document = try await open()
        #expect(document.message != nil && !document.hasCopy)
        #expect(opened.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: document.url.deletingLastPathComponent().path))
        var item = FileItem(name: ".env", path: remote.path, kind: .file, permissions: "-rw-------")
        #expect(RemoteFileEditor.canEdit(item))
        item.size = 4 * 1024 * 1024 + 1
        #expect(!RemoteFileEditor.canEdit(item))
        item.size = 0
        item.permissions = "prw-------"
        #expect(!RemoteFileEditor.canEdit(item))
        item.kind = .symbolicLink
        #expect(!RemoteFileEditor.canEdit(item))
    }

    private func open() async throws -> RemoteFileEditor.Document {
        let item = try #require(try await service.existingItem(at: remote.path))
        editor.open(item, server: server, generation: generation, service: service,
                    isCurrent: { [weak self] in self?.current == true }, onUploaded: { [weak self] in self?.uploads += 1 })
        let document = try #require(editor.selected)
        await document.task?.value
        return document
    }

    private func save(_ content: String, to document: RemoteFileEditor.Document) async throws {
        try Data(content.utf8).write(to: document.url, options: .atomic)
        await editor.checkForChanges()
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? NSNumber).intValue
    }
}
