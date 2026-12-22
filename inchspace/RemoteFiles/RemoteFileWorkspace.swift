import Combine
import Foundation

/// A tab keeps its own connection and file selections. The queue enforces one concurrency
/// limit across tabs, including downloads that share a local destination.
@MainActor
final class RemoteFileWorkspace: ObservableObject {
    let transfers: TransferManager
    @Published private(set) var tabs: [RemoteFileViewModel]
    @Published private(set) var active: RemoteFileViewModel
    struct CloseReview {
        let tab: RemoteFileViewModel
        let generation: UUID
        let edits: Set<RemoteFileEditor.PendingEdit>
    }
    @Published private(set) var closeReview: CloseReview?
    var pendingClose: RemoteFileViewModel? {
        get { closeReview?.tab }
        set {
            closeReview = newValue.map { tab in
                CloseReview(tab: tab, generation: tab.connectionGeneration, edits: tab.editor.pendingEdits(connectedOnly: false))
            }
        }
    }
    var drainingConnections = Set<UUID>()

    var hasPendingShutdownWork: Bool {
        transfers.isDraining || !drainingConnections.isEmpty || tabs.contains { tab in
            tab.deletion.running || tab.editor.documents.contains { $0.task != nil }
        }
    }

    func pendingOperations() async -> [String] {
        for tab in tabs { await tab.editor.checkForChanges() }
        let documents = tabs.flatMap(\.editor.documents)
        let active = transfers.transfers.count { $0.state == .waiting || $0.state == .transferring }
            + tabs.reduce(0) { $0 + $1.pendingTransferChecks } + documents.count { $0.task != nil }
        let edits = documents.count(where: \.pending)
        var messages: [String] = []
        if active > 0 { messages.append("\(active) 项文件传输尚未完成。") }
        if edits > 0 { messages.append("\(edits) 份编辑尚未回传，本地副本会保留。") }
        if tabs.contains(where: { $0.deletion.running }) { messages.append("文件删除操作正在进行。") }
        return messages
    }

    private let defaults: UserDefaults
    private let serviceFactory: RemoteFileViewModel.ServiceFactory
    private let makeEditor: @MainActor () -> RemoteFileEditor

    convenience init(defaults: UserDefaults = .standard, recoveryDirectory: URL? = nil,
                     serviceFactory: @escaping RemoteFileViewModel.ServiceFactory = { RemoteFileService(controlSuffix: $0, jumpHost: $1) }) {
        self.init(defaults: defaults, recoveryDirectory: recoveryDirectory, makeEditor: { RemoteFileEditor() }, serviceFactory: serviceFactory)
    }

    init(defaults: UserDefaults, recoveryDirectory: URL?,
         makeEditor: @escaping @MainActor () -> RemoteFileEditor,
         serviceFactory: @escaping RemoteFileViewModel.ServiceFactory = { RemoteFileService(controlSuffix: $0, jumpHost: $1) }) {
        self.defaults = defaults
        self.serviceFactory = serviceFactory
        self.makeEditor = makeEditor
        transfers = TransferManager(recoveryDirectory: recoveryDirectory)
        let first = RemoteFileViewModel(defaults: defaults, transfers: transfers, editor: makeEditor(), serviceFactory: serviceFactory)
        tabs = [first]
        active = first
        first.workspace = self
        transfers.onTransferEnded = { [weak self] transfer in
            guard let self, let owner = self.owner(of: transfer) else { return }
            owner.transferEnded(transfer)
            if owner !== self.active, transfer.direction == .download, transfer.state == .completed,
               self.active.localPath == (transfer.destination as NSString).deletingLastPathComponent {
                self.active.refreshLocal()
            }
        }
    }

    func owner(of transfer: FileTransfer) -> RemoteFileViewModel? {
        tabs.first { $0.connectionGeneration == transfer.connectionGeneration }
    }

    func reconnect(_ transfer: FileTransfer, in manager: ServerManager) {
        guard transfers.transfers.contains(where: { $0.attemptID == transfer.attemptID && $0.awaitingConnection }),
              let record = transfers.record(for: transfer.id) else { return }
        guard let server = record.route.savedServer(in: manager.servers) else {
            active.presentedError = ServerPresentedError("原服务器或跳板机配置已更改或移除。请先恢复原配置，或取消此任务并重新选择文件。")
            return
        }
        open(server, in: manager)
        active.showsTransfers = true
    }

    func open(_ requested: Server, in manager: ServerManager, directory: String? = nil) {
        guard let server = requested.savedConnection(in: manager.servers) else {
            active.presentedError = ServerPresentedError("服务器配置已更改或移除，请重新选择服务器。")
            return
        }
        do {
            let jump = try manager.sftpJumpHost(for: server)
            if let existing = tabs.first(where: { $0.currentServer(in: manager)?.id == server.id }) {
                select(existing)
            } else if active.selectedServer != nil || !active.editor.documents.isEmpty {
                newTab()
            }
            active.serverManager = manager
            active.requestConnection(to: server, credential: manager.credential(for: server), jumpHost: jump, directory: directory)
        } catch { active.presentedError = ServerPresentedError(error) }
    }

    func newTab() {
        let tab = RemoteFileViewModel(defaults: defaults, transfers: transfers, editor: makeEditor(), serviceFactory: serviceFactory)
        tab.workspace = self
        tab.showsLocalPane = false
        if tab.localPath != active.localPath { tab.navigateLocal(to: active.localPath) }
        tabs.append(tab)
        active = tab
    }

    func select(_ tab: RemoteFileViewModel) {
        guard active !== tab, tabs.contains(where: { $0 === tab }) else { return }
        active = tab
        tab.refreshLocal()
    }

    func selectRelative(_ delta: Int) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0 === active }) else { return }
        select(tabs[(index + delta % tabs.count + tabs.count) % tabs.count])
    }

    func requestClose(_ tab: RemoteFileViewModel) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        let generation = tab.connectionGeneration
        tab.editor.checkBeforeLeaving { [weak self, weak tab] in
            guard let self, let tab, tab.connectionGeneration == generation,
                  self.tabs.contains(where: { $0 === tab }) else { return }
            if tab.hasPendingWork || tab.editor.hasPendingChanges || tab.deletion.running {
                self.pendingClose = tab
            } else { self.close(tab) }
        }
    }

    func confirmClose(_ review: CloseReview) {
        let tab = review.tab
        guard tab.connectionGeneration == review.generation, tabs.contains(where: { $0 === tab }) else { return }
        pendingClose = nil
        tab.editor.checkBeforeLeaving { [weak self, weak tab] in
            guard let self, let tab, tab.connectionGeneration == review.generation,
                  self.tabs.contains(where: { $0 === tab }) else { return }
            // An editor can save while the transfer confirmation is on screen.
            if tab.editor.pendingEdits(connectedOnly: false).isSubset(of: review.edits) { self.close(tab) }
            else { self.pendingClose = tab }
        }
    }

    func close(_ tab: RemoteFileViewModel) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        pendingClose = nil
        tab.deletion.cancel()
        tab.disconnect()
        if tabs.count == 1 { newTab() }
        tabs.remove(at: index)
        if active === tab { select(tabs[min(index, tabs.count - 1)]) }
    }

    func disconnectAll() {
        pendingClose = nil
        for tab in tabs { tab.disconnect() }
    }

    func prepareForTermination(timeout: Duration = .seconds(4)) async {
        transfers.beginTermination()
        for tab in tabs { tab.deletion.cancel() }
        disconnectAll()
        // Plans are already durable. Give child processes time to stop and save exact offsets,
        // without holding up Quit indefinitely if an SSH operation cannot reach the server.
        let deadline = ContinuousClock.now + timeout
        while hasPendingShutdownWork && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }
}
