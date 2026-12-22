import AppKit
import Observation

/// Opening the manual sheet gives the caller no access to the vault or the panel contents.
@MainActor
protocol BitwardenPanelOpening: AnyObject {
    @discardableResult func openBitwarden() -> Bool
}

@Observable @MainActor
final class BitwardenPanel: BitwardenPanelOpening {
    nonisolated static let acknowledgement = "已请求打开 Bitwarden 密码查询。请在本机面板中搜索、查看或复制密码。"
    var isPresented = false

    @discardableResult func openBitwarden() -> Bool {
        guard !isPresented else { return false }
        isPresented = true
        return true
    }
}

@Observable @MainActor
final class BitwardenStore {
    static let shared = BitwardenStore()

    enum Phase: Equatable {
        case checking, missing, unavailable, signedOut, signingIn(BitwardenLoginConfiguration), locked, paused, ready
    }
    enum Access { case reveal, copy }
    private enum OperationScope { case session, presentation, access }

    private(set) var phase = Phase.checking {
        didSet {
            unlockID = phase == .ready ? UUID() : nil
            resetIdleTimer()
        }
    }
    // Local identity for this unlock only. It is unrelated to the CLI session key.
    private(set) var unlockID: UUID?
    private(set) var account: BitwardenAccount?
    private(set) var activity: String?
    private(set) var error: BitwardenError?
    private(set) var notice: String?
    private(set) var results: [BitwardenLogin]?
    private(set) var selected: BitwardenLogin?
    private(set) var revealed: String?
    private(set) var automaticUnlock = false
    var rememberOnUnlock = false
    private var restorable: (any BitwardenRestorableVault)? { vault as? any BitwardenRestorableVault }
    var canRemember: Bool { restorable != nil }
    private let defaults: UserDefaults
    var lockOnSuspend: Bool {
        didSet { defaults.set(lockOnSuspend, forKey: "bitwarden.lockOnSuspend") }
    }
    var idleMinutes: Int {
        didSet {
            defaults.set(idleMinutes, forKey: "bitwarden.idleMinutes")
            resetIdleTimer()
        }
    }
    var masterPassword = ""
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            if operationScope == .presentation { cancelOperation() }
            clearResults()
            resetIdleTimer()
        }
    }

    private let vault: any BitwardenVault
    private let auth: BitwardenDeviceAuth
    private let clipboard: BitwardenClipboard
    private let revealLimit: Duration
    @ObservationIgnored weak var window: NSWindow?
    var hostID: UUID?
    private let activeCheck: (@MainActor () -> Bool)?
    @ObservationIgnored private var lifecycleObserver: BitwardenLifecycleObserver?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var operationScope: OperationScope?
    @ObservationIgnored private var hideTimer: Task<Void, Never>?
    @ObservationIgnored private var idleTimer: Task<Void, Never>?
    @ObservationIgnored private var focusRevision = 0

    init(vault: (any BitwardenVault)? = nil, auth: BitwardenDeviceAuth? = nil,
         clipboard: BitwardenClipboard? = nil, revealLimit: Duration = .seconds(15),
         isActive: (@MainActor () -> Bool)? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.lockOnSuspend = defaults.bool(forKey: "bitwarden.lockOnSuspend")
        let interval = defaults.integer(forKey: "bitwarden.idleMinutes")
        self.idleMinutes = [5, 15, 60].contains(interval) ? interval : 0
        self.vault = vault ?? BitwardenCLI.shared
        self.auth = auth ?? BitwardenDeviceAuth()
        self.clipboard = clipboard ?? .shared
        self.revealLimit = revealLimit
        self.activeCheck = isActive
        self.lifecycleObserver = BitwardenLifecycleObserver(
            onSuspend: { [weak self] in self?.suspend() },
            onResume: { [weak self] in self?.resumeIfNeeded() },
            onTerminate: { [weak self] in self?.endApplicationSession() })
    }

    var canSearch: Bool {
        phase == .ready && activity == nil && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isActive() -> Bool {
        if let activeCheck { return activeCheck() }
        guard let window else { return false }
        return NSApp.isActive && window.isKeyWindow && window.isVisible && !window.isMiniaturized
    }

    func checkAccount(afterLogin: Bool = false) {
        guard activity == nil, phase != .ready else { return }
        phase = .checking
        account = nil
        automaticUnlock = false
        rememberOnUnlock = false
        masterPassword = ""
        perform("正在检查 Bitwarden CLI…") {
            let current = try await self.vault.account()
            try Task.checkCancellation()
            self.account = current
            guard let current else {
                self.phase = .signedOut
                if afterLogin { self.error = .login }
                return
            }
            if let restorable = self.restorable, restorable.hasRememberedSession {
                self.activity = "正在本机恢复解锁…"
                do {
                    let restored = try await restorable.restoreSession(for: current)
                    try Task.checkCancellation()
                    if restored {
                        self.automaticUnlock = true
                        self.phase = .ready
                        return
                    }
                    self.error = .locked
                } catch {
                    try Task.checkCancellation()
                    self.error = error as? BitwardenError ?? .keychain
                }
                self.rememberOnUnlock = restorable.hasRememberedSession
            }
            self.phase = .locked
        }
    }

    func beginLogin(server: String) {
        guard phase == .signedOut else { return }
        perform("正在连接 Bitwarden…", scope: .presentation) {
            let config = try await self.vault.prepareLogin(server: server)
            try Task.checkCancellation()
            self.phase = .signingIn(config)
        }
    }

    func finishLogin(success: Bool) {
        guard case .signingIn = phase else { return }
        guard success else {
            phase = .signedOut
            error = .login
            return
        }
        checkAccount(afterLogin: true)
    }

    func unlock() {
        guard phase == .locked, activity == nil, let account, !masterPassword.isEmpty else { return }
        let remember = rememberOnUnlock
        let password = masterPassword
        masterPassword = ""
        perform("正在解锁…") {
            try await self.vault.unlock(password)
            try Task.checkCancellation()
            if let restorable = self.restorable, remember || restorable.hasRememberedSession {
                try await self.updateAutomaticUnlock(remember, for: account, in: restorable)
            }
            self.phase = .ready
        }
    }

    func setAutomaticUnlock(_ enabled: Bool) {
        guard phase == .ready || (phase == .locked && !enabled), activity == nil, let account, let restorable,
              restorable.hasRememberedSession != enabled else { return }
        perform(enabled ? "正在开启自动解锁…" : "正在关闭自动解锁…") {
            try await self.updateAutomaticUnlock(enabled, for: account, in: restorable)
        }
    }

    private func updateAutomaticUnlock(_ enabled: Bool, for account: BitwardenAccount,
                                       in vault: any BitwardenRestorableVault) async throws {
        do { try await vault.rememberSession(enabled, for: account) }
        catch {
            try Task.checkCancellation()
            self.error = .keychain
        }
        try Task.checkCancellation()
        rememberOnUnlock = vault.hasRememberedSession
        automaticUnlock = rememberOnUnlock && enabled
    }

    func search() { search(for: query) }

    func search(for text: String, syncFirst: Bool = false) {
        guard phase == .ready, activity == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        query = text
        clearResults()
        perform(syncFirst ? "正在同步密码库…" : "正在搜索…", scope: .presentation) {
            if syncFirst {
                try await self.vault.sync()
                try Task.checkCancellation()
                guard self.query == text else { return }
                self.activity = "正在搜索…"
            }
            let items = try await self.vault.search(text)
            try Task.checkCancellation()
            guard self.query == text else { return }
            self.results = items
            if items.count == 1 { self.select(items.first?.id) }
            if syncFirst { self.notice = "密码库已同步，结果已刷新。" }
        }
    }

    func select(_ id: UUID?) {
        let item = results?.first { $0.id == id }
        guard selected != item else { return }
        resetIdleTimer()
        hide()
        selected = item
        notice = nil
        error = nil
    }

    func copyUsername(for item: BitwardenLogin) {
        guard phase == .ready, activity == nil, isActive(), !item.username.isEmpty,
              results?.contains(item) == true else { return }
        resetIdleTimer()
        hide()
        error = nil
        notice = nil
        guard clipboard.copy(item.username) else { error = .copy; return }
        notice = "用户名已复制，请在 30 秒内粘贴。"
    }

    func access(_ access: Access) {
        guard phase == .ready, activity == nil, let item = selected, isActive() else { return }
        guard !item.restricted else { error = .restricted; return }
        hide()
        perform("正在验证身份…", scope: .access) { [self] in
            guard await self.auth.authenticate() else { throw BitwardenError.authentication }
            try Task.checkCancellation()
            // The system authentication dialog may still be returning focus to this window.
            if !self.isActive() { try await Task.sleep(for: .milliseconds(250)) }
            guard self.isActive() else { throw BitwardenError.authentication }
            guard self.selected == item else { throw BitwardenError.changed }
            // After the system prompt, any further focus loss invalidates this read,
            // even if the user switches back before the CLI finishes.
            let focus = self.focusRevision
            self.activity = "正在读取所选登录项…"
            let value = try await self.vault.password(for: item)
            try Task.checkCancellation()
            guard self.focusRevision == focus, self.isActive() else { throw BitwardenError.authentication }
            guard self.selected == item, self.phase == .ready else { throw BitwardenError.changed }
            switch access {
            case .reveal:
                self.revealed = value
                self.hideTimer = Task { [weak self, revealLimit = self.revealLimit] in
                    do { try await Task.sleep(for: revealLimit) } catch { return }
                    self?.hide()
                }
            case .copy:
                guard self.clipboard.copy(value) else { throw BitwardenError.copy }
                self.notice = "密码已复制，请在 30 秒内粘贴。锁定密码库会提前清除。"
            }
        }
    }

    func hide() {
        hideTimer?.cancel()
        hideTimer = nil
        revealed = nil
    }

    func resignFocus() {
        focusRevision &+= 1
        hide()
        masterPassword = ""
    }

    func concealForBackground() {
        if operationScope == .access { cancelOperation() }
        resignFocus()
    }

    func sync() {
        guard phase == .ready, activity == nil else { return }
        if results != nil && canSearch { search(for: query, syncFirst: true); return }
        clearResults()
        perform("正在同步密码库…") {
            try await self.vault.sync()
            try Task.checkCancellation()
            self.notice = "密码库已同步。"
        }
    }

    func logout() {
        guard phase == .locked, activity == nil else { return }
        masterPassword = ""
        perform("正在退出登录…") {
            try await self.vault.logout()
            try Task.checkCancellation()
            self.account = nil
            self.automaticUnlock = false
            self.rememberOnUnlock = false
            self.phase = .signedOut
        }
    }

    private func cancelOperation() {
        operation?.cancel()
        operation = nil
        operationScope = nil
        activity = nil
        auth.cancel()
    }

    /// Leave the authorized session and timed clipboard intact when a local UI goes away.
    func clearTransientState() {
        if operationScope == .presentation || operationScope == .access { cancelOperation() }
        if case .signingIn = phase { phase = .signedOut }
        masterPassword = ""
        query = ""
        clearResults()
    }

    private func endAccess() {
        cancelOperation()
        clearTransientState()
        clipboard.clearIfOwned()
        if phase == .checking { phase = .unavailable }
        if account != nil { phase = .locked }
        automaticUnlock = false
        rememberOnUnlock = false
    }

    private func resetIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
        guard phase == .ready, idleMinutes > 0 else { return }
        let delay = Duration.seconds(idleMinutes * 60)
        idleTimer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.idleTimeoutReached()
        }
    }

    func idleTimeoutReached() {
        guard idleMinutes > 0, phase == .ready else { return }
        // Automatic access is an explicit opt-in. Clear the visible results and the in-process
        // session, and leave the saved grant for next time the user opens or resumes the vault.
        if automaticUnlock {
            endApplicationSession()
            phase = .paused
        } else { lock() }
    }

    func suspend() {
        clipboard.clearIfOwned()
        guard lockOnSuspend else { clearTransientState(); return }
        guard phase == .ready || phase == .checking || phase == .locked else { clearTransientState(); return }
        if phase == .checking || restorable?.hasRememberedSession == true {
            endApplicationSession()
            phase = .checking
        } else { lock() }
    }

    func resumeIfNeeded() {
        guard phase == .checking, activity == nil, hostID != nil, isActive() else { return }
        checkAccount()
    }

    func endApplicationSession() {
        endAccess()
        if let restorable { restorable.endApplicationSession() }
        else { vault.lock() }
    }

    /// A manual lock always revokes automatic access, including after a relaunch.
    func lock() {
        endAccess()
        vault.lock()
    }

    private func clearResults() {
        hide()
        results = nil
        selected = nil
        notice = nil
        error = nil
    }

    private func perform(_ message: String, scope: OperationScope = .session,
                         action: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        resetIdleTimer()
        operationScope = scope
        activity = message
        error = nil
        notice = nil
        operation = Task {
            defer {
                if !Task.isCancelled {
                    self.operation = nil
                    self.operationScope = nil
                    self.activity = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await action()
            } catch {
                guard !Task.isCancelled else { return }
                let reason = error as? BitwardenError ?? .command
                if reason == .notInstalled { self.phase = .missing; return }
                if self.phase == .checking { self.phase = .unavailable }
                if reason == .locked { self.lock() }
                if reason == .changed { self.clearResults() }
                self.error = reason
            }
        }
    }
}
