import Combine
import Foundation

/// A tab keeps its own connection and file selections. The queue enforces one concurrency
/// limit across tabs, including downloads that share a local destination.
@MainActor
final class RemoteFileWorkspace: ObservableObject {
    let transfers: TransferManager
    @Published private(set) var tabs: [RemoteFileViewModel]
    @Published private(set) var active: RemoteFileViewModel
    @Published var pendingClose: RemoteFileViewModel?
    var drainingConnections = Set<UUID>()

    var hasPendingShutdownWork: Bool {
        transfers.isDraining || !drainingConnections.isEmpty || tabs.contains { tab in
            tab.editor.documents.contains { $0.task != nil }
        }
    }

    private let defaults: UserDefaults
    private let serviceFactory: RemoteFileViewModel.ServiceFactory

    init(defaults: UserDefaults = .standard, recoveryDirectory: URL? = nil,
         serviceFactory: @escaping RemoteFileViewModel.ServiceFactory = { RemoteFileService(controlSuffix: $0, jumpHost: $1) }) {
        self.defaults = defaults
        self.serviceFactory = serviceFactory
        transfers = TransferManager(recoveryDirectory: recoveryDirectory)
        let first = RemoteFileViewModel(defaults: defaults, transfers: transfers, serviceFactory: serviceFactory)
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
        let tab = RemoteFileViewModel(defaults: defaults, transfers: transfers, serviceFactory: serviceFactory)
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
        if tab.hasPendingWork || tab.editor.hasPendingChanges || tab.deletion.running {
            pendingClose = tab
        } else { close(tab) }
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

    func prepareForTermination() async {
        disconnectAll()
        // Plans are already durable. Give child processes time to stop and save exact offsets,
        // without holding up Quit indefinitely if an SSH operation cannot reach the server.
        let deadline = ContinuousClock.now + .seconds(4)
        while hasPendingShutdownWork && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }
}
