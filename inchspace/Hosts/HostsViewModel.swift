import AppKit
import Combine
import Foundation

struct HostEditorDraft: Identifiable {
    let id = UUID()
    var entry: HostEntry?
    var address = "127.0.0.1"
    var hostnames = ""
    var comment = ""
}

@MainActor
final class HostsViewModel: ObservableObject {
    @Published var document = HostsDocument(lines: [], endsWithNewline: true) {
        didSet { reviewRevision = UUID() }
    }
    // A failed refresh leaves the previous rows visible but invalidates their review.
    @Published private(set) var reviewRevision: UUID?
    @Published var searchText = ""
    @Published var filter: HostsFilter = .all
    @Published var editor: HostEditorDraft?
    @Published var deletion: [HostEntry] = []
    @Published var imported: [HostEntry] = []
    @Published var presentedError: ServerPresentedError?
    @Published var successMessage: String?
    @Published var showsRaw = false
    @Published var showsBackups = false
    @Published var backups: [URL] = []
    @Published var restorePreview: HostsRestorePreview?
    @Published var previewing = false
    @Published var isSaving = false
    private let service = HostsService()
    private let writeDocument: @Sendable (HostsDocument, String) throws -> Void

    init(writeDocument: @escaping @Sendable (HostsDocument, String) throws -> Void = { document, original in
        try HostsService().save(document, replacing: original)
    }) { self.writeDocument = writeDocument }

    var entries: [HostEntry] {
        document.entries.filter { entry in
            let matchesFilter = filter == .all || (filter == .enabled ? entry.enabled : !entry.enabled)
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            return matchesFilter && (query.isEmpty || entry.address.localizedCaseInsensitiveContains(query) || entry.hostnameText.localizedCaseInsensitiveContains(query) || entry.comment.localizedCaseInsensitiveContains(query))
        }
    }

    @Published private(set) var hasLoaded = false

    func load() { load(using: service.load) }

    func load(using read: () throws -> HostsDocument) {
        defer { hasLoaded = true }
        do { document = try read() }
        catch { reviewRevision = nil; presentedError = ServerPresentedError(error) }
    }

    func newEntry() { editor = HostEditorDraft() }
    func edit(_ entry: HostEntry) { editor = HostEditorDraft(entry: entry, address: entry.address, hostnames: entry.hostnameText, comment: entry.comment) }

    func saveEditor(_ draft: HostEditorDraft) {
        var changed = document
        let hostnames = draft.hostnames.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        do {
            if let entry = draft.entry { try service.update(entry, address: draft.address.trimmingCharacters(in: .whitespaces), hostnames: hostnames, comment: draft.comment, in: &changed) }
            else { try service.add(address: draft.address.trimmingCharacters(in: .whitespaces), hostnames: hostnames, comment: draft.comment, to: &changed) }
            editor = nil; apply(changed)
        } catch { presentedError = ServerPresentedError(error) }
    }

    func toggle(_ entry: HostEntry) {
        var changed = document
        do { try service.setEnabled(!entry.enabled, for: entry, in: &changed); apply(changed) }
        catch { presentedError = ServerPresentedError(error) }
    }

    func prepareImport(_ text: String) {
        do { imported = try HostsParser().importedEntries(text) }
        catch { presentedError = ServerPresentedError(error) }
    }

    func batchChange(_ change: HostsService.BatchChange, ids: [UUID]) async throws -> [UUID: AppBatchOutcome] {
        var changed = document
        let requested = Set(ids)
        let skipped = service.change(change, ids: requested, in: &changed)
        let present = Set(document.entries.map(\.id))
        var outcomes = Dictionary(uniqueKeysWithValues: skipped.map { ($0.id, AppBatchOutcome.skipped("\($0.hostnameText) · 系统记录受保护")) })
        for id in requested.subtracting(present) { outcomes[id] = .skipped("映射已不存在") }
        do { try await saveBatch(changed) }
        catch { for id in requested where outcomes[id] == nil { outcomes[id] = .failed(error.localizedDescription) } }
        return outcomes
    }

    func importMappings(_ entries: [HostEntry]) async throws -> [UUID: AppBatchOutcome] {
        var changed = document
        service.appendImported(entries, to: &changed)
        var outcomes = Dictionary(uniqueKeysWithValues: entries.filter(\.isSystem).map { ($0.id, AppBatchOutcome.skipped("\($0.hostnameText) · 系统记录受保护")) })
        do { try await saveBatch(changed) }
        catch { for entry in entries where !entry.isSystem { outcomes[entry.id] = .failed(error.localizedDescription) } }
        return outcomes
    }

    private func saveBatch(_ changed: HostsDocument) async throws {
        guard !isSaving else { throw SystemToolError(message: "正在写入 Hosts，请稍后重试。") }
        let original = document.rendered
        guard original != changed.rendered else { return }
        isSaving = true
        reviewRevision = nil
        defer { isSaving = false }
        let write = writeDocument
        try await Task.detached { try write(changed, original) }.value
        document = HostsParser().parse(changed.rendered)
    }

    func loadBackups() {
        presentedError = nil
        restorePreview = nil
        do { backups = try service.backups(); showsBackups = true }
        catch { presentedError = ServerPresentedError(error) }
    }

    func previewRestore(_ backup: URL) {
        guard !isSaving, !previewing else { return }
        presentedError = nil
        previewing = true
        let service = self.service
        Task {
            defer { previewing = false }
            do { restorePreview = try await Task.detached { try service.previewRestore(backup) }.value }
            catch { presentedError = ServerPresentedError(error) }
        }
    }

    func restore(_ preview: HostsRestorePreview) {
        guard !isSaving, preview.hasChanges else { return }
        isSaving = true
        reviewRevision = nil
        let service = self.service
        Task {
            defer { restorePreview = nil; isSaving = false }
            do {
                try await Task.detached { try service.restore(preview) }.value
                document = try service.load()
                showsBackups = false
                successMessage = "Hosts 备份已恢复。"
            } catch {
                // A failed or cancelled install may still have rotated the pre-restore backup.
                if let latest = try? service.backups() { backups = latest }
                presentedError = ServerPresentedError(error)
            }
        }
    }

    func flushDNS() {
        let service = self.service
        Task {
            let success = await Task.detached { service.flushDNS() }.value
            if success { successMessage = "DNS 缓存已刷新。" }
            else { presentedError = ServerPresentedError(SystemToolError(message: "未能刷新 DNS 缓存。请稍后再次选择刷新 DNS。")) }
        }
    }

    func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }

    private func apply(_ changed: HostsDocument) {
        guard !isSaving else { return }
        let original = document.rendered
        isSaving = true
        reviewRevision = nil
        let write = writeDocument
        Task {
            defer { isSaving = false }
            do { try await Task.detached { try write(changed, original) }.value; document = HostsParser().parse(changed.rendered); successMessage = "Hosts 已保存。" }
            catch { presentedError = ServerPresentedError(error) }
        }
    }
}
