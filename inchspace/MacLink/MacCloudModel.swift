import AppKit
import Combine
import Foundation

/// Runs at app scope, including when only the menu bar is visible. Enabling is a
/// local decision and is never synchronized as an application preference.
@MainActor final class MacCloudModel: ObservableObject {
    typealias Factory = @Sendable (String?) throws -> (MacCloudSession, String)
    static let shared = MacCloudModel()
    private static let preference = "macLink.enabledAccount.v1"
    private let defaults: UserDefaults
    private let factory: Factory
    private var session: MacCloudSession?
    private var work: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var sleeper: Task<Bool, Never>?
    private let retryDelay: Duration
    private var generation = UUID()
    private var watcher: MacCloudDirectoryWatcher?
    private let pathObserver = NetworkHealthPathObserver()
    private var wake: AnyCancellable?
    private var lastPath: NetworkHealthPath?
    private var updatePending = false
    private var forceRefreshPending = false
    private var idleExponent = 0
    private var pageVisible = false
    private var recentActivityUntil = Date.distantPast
    private var pollFailures = 0
    @Published private(set) var enabled = false
    @Published private(set) var connecting = false
    @Published private(set) var snapshot: MacCloudSnapshot?
    @Published private(set) var message: String?
    @Published private(set) var syncFailure: String?
    @Published private(set) var directoryEventsActive = true

    init(defaults: UserDefaults = .standard, retryDelay: Duration = .seconds(30),
         factory: @escaping Factory = { try MacCloudSession.personal(account: $0) }) {
        self.defaults = defaults
        self.factory = factory
        self.retryDelay = retryDelay
    }

    func restore() {
        guard let account = defaults.string(forKey: Self.preference) else { return }
        start(account: account)
    }

    func enable() { start(account: nil) }

    private func start(account: String?) {
        guard work == nil else { return }
        retry?.cancel()
        retry = nil
        let token = UUID()
        generation = token
        enabled = account != nil
        connecting = true
        message = nil
        syncFailure = nil
        pollFailures = 0
        idleExponent = 0
        work = Task { [weak self, factory] in
            do {
                let (endpoint, binding) = try await Task.detached(priority: .utility) { try factory(account) }.value
                try Task.checkCancellation()
                let state = try await endpoint.start()
                guard let self, self.generation == token, !Task.isCancelled else {
                    await endpoint.stop(withdraw: false)
                    return
                }
                self.session = endpoint
                self.snapshot = state
                self.defaults.set(binding, forKey: Self.preference)
                self.enabled = true
                self.connecting = false
                self.observe(endpoint)
            } catch {
                guard self?.generation == token else { return }
                self?.connecting = false
                self?.message = Self.reason(error)
                self?.work = nil
                if account != nil, (error as? MacLinkError)?.kind == .driveUnavailable {
                    self?.retryRestore()
                }
                return
            }
            while !Task.isCancelled {
                guard let self, self.generation == token else { return }
                if self.updatePending {
                    let force = self.forceRefreshPending
                    self.updatePending = false
                    self.forceRefreshPending = false
                    await self.update(force: force)
                    continue
                }
                let delay = self.nextDelay()
                let sleep = Task<Bool, Never> {
                    do {
                        try await Task.sleep(for: delay)
                        return true
                    } catch { return false }
                }
                self.sleeper = sleep
                let natural = await sleep.value
                guard self.generation == token, !Task.isCancelled else { return }
                self.sleeper = nil
                if natural, !self.updatePending {
                    await self.update(force: false)
                }
            }
        }
    }

    private func observe(_ endpoint: MacCloudSession) {
        let watcher = MacCloudDirectoryWatcher { [weak self] in self?.event(force: false, active: 15) }
        directoryEventsActive = watcher.start(url: endpoint.cloudRoot)
        self.watcher = watcher
        pathObserver.start { [weak self] path in
            guard let self, self.session != nil else { return }
            let changed = self.lastPath != nil && self.lastPath != path
            self.lastPath = path
            if changed { self.event(force: true, active: 30) }
        }
        wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] (_: Notification) in
                MainActor.assumeIsolated {
                    self?.event(force: true, active: 30)
                }
            }
    }

    private func nextDelay() -> Duration {
        let fast = pageVisible || Date() < recentActivityUntil ||
            (snapshot?.syncHealth.pendingRequests ?? 0) > 0
        if fast {
            idleExponent = 0
            return .seconds(3)
        }
        let exponent = min(5, max(idleExponent, pollFailures))
        idleExponent = min(5, exponent + 1)
        return .seconds(Self.pollDelaySeconds(exponent: exponent, fast: false,
                                              directoryEventsActive: directoryEventsActive))
    }

    nonisolated static func pollDelaySeconds(exponent: Int, fast: Bool, directoryEventsActive: Bool) -> Double {
        if fast { return 3 }
        let cap = directoryEventsActive ? 60 : 15
        return Double(min(cap, 3 * (1 << min(5, max(0, exponent)))))
    }

    private func event(force: Bool, active: TimeInterval) {
        guard session != nil else { return }
        recentActivityUntil = max(recentActivityUntil, Date().addingTimeInterval(active))
        updatePending = true
        forceRefreshPending = forceRefreshPending || force
        sleeper?.cancel()
    }

    private func noteActivity(_ seconds: TimeInterval = 60) {
        recentActivityUntil = max(recentActivityUntil, Date().addingTimeInterval(seconds))
        idleExponent = 0
        guard session != nil else { return }
        updatePending = true
        sleeper?.cancel()
    }

    func setPageVisible(_ visible: Bool) {
        pageVisible = visible
        if visible { event(force: false, active: 60) }
    }

    func applicationBecameActive() {
        event(force: false, active: 30)
    }

    private func retryRestore() {
        retry?.cancel()
        retry = Task { [weak self, retryDelay] in
            do { try await Task.sleep(for: retryDelay) } catch { return }
            self?.restore()
        }
    }

    func refresh() {
        if session == nil {
            if !connecting { restore() }
            return
        }
        noteActivity()
        event(force: true, active: 60)
    }

    private func update(force: Bool) async {
        guard let session else { return }
        do {
            let state = try await session.poll(force: force)
            guard self.session === session, !Task.isCancelled else { return }
            if snapshot != state { snapshot = state }
            if message != nil { message = nil }
            syncFailure = nil
            pollFailures = 0
        } catch is CancellationError {
            return
        } catch {
            guard self.session === session, !Task.isCancelled else { return }
            let reason = Self.reason(error)
            let kind = (error as? MacLinkError)?.kind
            if kind == .accountChanged || kind == .driveUnavailable {
                MacAssistController.shared.stopAll()
                self.session = nil
                snapshot = nil
                watcher?.stop()
                watcher = nil
                pathObserver.stop()
                wake = nil
                work?.cancel()
                work = nil
                sleeper?.cancel()
                sleeper = nil
                Task { await session.stop(withdraw: false) }
                message = reason
                if kind == .driveUnavailable { retryRestore() }
                return
            }
            pollFailures = min(pollFailures + 1, 5)
            idleExponent = max(idleExponent, pollFailures)
            syncFailure = reason
            if var state = snapshot {
                state.syncHealth.lastError = reason
                state.syncHealth.lastErrorAt = Date()
                state.syncHealth.consecutiveFailures = pollFailures
                snapshot = state
            }
        }
    }

    func stop(disable: Bool) {
        if session != nil { MacAssistController.shared.stopAll() }
        generation = UUID()
        retry?.cancel()
        retry = nil
        work?.cancel()
        work = nil
        sleeper?.cancel()
        sleeper = nil
        watcher?.stop()
        watcher = nil
        pathObserver.stop()
        wake = nil
        lastPath = nil
        directoryEventsActive = true
        updatePending = false
        forceRefreshPending = false
        if disable { defaults.removeObject(forKey: Self.preference) }
        if let session { Task { await session.stop(withdraw: disable) } }
        session = nil
        enabled = false
        connecting = false
        message = nil
        syncFailure = nil
        snapshot = nil
    }

    func share(_ url: URL, writable: Bool, with peer: MacCloudPeer) async throws {
        guard let session else { throw MacCloudDrive.unavailable }
        noteActivity()
        let state = try await session.share(url, writable: writable, with: peer)
        if self.session === session { snapshot = state }
    }

    func revoke(_ grant: MacCloudGrant) {
        guard let session else { return }
        noteActivity()
        Task {
            do {
                let state = try await session.revoke(grant.id)
                if self.session === session { snapshot = state }
            } catch {
                if self.session === session { syncFailure = "未能撤销授权，请检查本机存储空间，或先关闭「我的 Mac」。" }
            }
        }
    }

    func send(_ request: MacFileRequest, to peer: MacCloudPeer) async throws -> MacFileReply {
        guard let session, message == nil else { throw MacLinkError(message ?? "我的 Mac 已关闭。") }
        noteActivity()
        do {
            let result = try await session.send(request, to: peer)
            guard self.session === session else { throw CancellationError() }
            snapshot = await session.snapshot
            noteActivity()
            return result
        } catch {
            if self.session === session { snapshot = await session.snapshot }
            throw error
        }
    }

    func requestAssistance(_ peer: MacCloudPeer) {
        guard let session, message == nil else { return }
        guard peer.supportsLive else {
            syncFailure = "对方版本不支持远程协助，请先更新两台 Mac 上的寸空间。"
            return
        }
        noteActivity()
        MacAssistController.shared.open(peer: peer) { [weak self] data in
            guard let self, self.session === session, self.message == nil else { throw CancellationError() }
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.session === session else { return }
                    self.snapshot = await session.snapshot
                    self.noteActivity()
                }
            }
            return try await session.assistRequest(data, to: peer)
        }
    }

    func deployRelay(_ endpoint: MacRelayEndpoint?, serverID: UUID?, localID: String) async throws {
        guard let session, snapshot?.keys.id == localID else { throw MacCloudDrive.changed }
        noteActivity()
        let state = try await session.deploy(endpoint, serverID: serverID)
        guard self.session === session else { throw MacCloudDrive.changed }
        snapshot = state
    }

    func choose(_ mode: MacRelayMode) async throws {
        guard let session else { throw MacCloudDrive.unavailable }
        noteActivity()
        MacAssistController.shared.stopAll()
        let state = try await session.setMode(mode)
        if self.session === session { snapshot = state }
    }

    func setBlocked(_ blocked: Bool, peerID: String, onServer: Bool = false) async throws {
        guard let session else { throw MacCloudDrive.unavailable }
        noteActivity()
        if blocked { MacAssistController.shared.stopAll() }
        let state = try await session.setBlocked(blocked, peerID: peerID, onServer: onServer)
        if self.session === session { snapshot = state }
    }

    private static func reason(_ error: Error) -> String {
        (error as? MacLinkError)?.message ?? "无法同步。请检查本机存储空间、iCloud 云盘和文件夹访问权限。"
    }
}
