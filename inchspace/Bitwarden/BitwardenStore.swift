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
        case checking, missing, unavailable, signedOut, signingIn(BitwardenLoginConfiguration), locked, ready
    }
    enum Access { case reveal, copy }
    private enum OperationScope { case session, presentation, access }

    private(set) var phase = Phase.checking {
        didSet { unlockID = phase == .ready ? UUID() : nil }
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
    var masterPassword = ""
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            clearResults()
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
    @ObservationIgnored private var focusRevision = 0

    init(vault: (any BitwardenVault)? = nil, auth: BitwardenDeviceAuth? = nil,
         clipboard: BitwardenClipboard? = nil, revealLimit: Duration = .seconds(15),
         isActive: (@MainActor () -> Bool)? = nil) {
        self.vault = vault ?? BitwardenCLI.shared
        self.auth = auth ?? BitwardenDeviceAuth()
        self.clipboard = clipboard ?? .shared
        self.revealLimit = revealLimit
        self.activeCheck = isActive
        self.lifecycleObserver = BitwardenLifecycleObserver(
            onSuspend: { [weak self] in self?.clearTransientState() },
            onTerminate: { [weak self] in self?.lock() })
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
        masterPassword = ""
        perform("正在检查 Bitwarden CLI…") {
            let current = try await self.vault.account()
            try Task.checkCancellation()
            self.account = current
            self.phase = current == nil ? .signedOut : .locked
            if afterLogin, current == nil { self.error = .login }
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
        guard phase == .locked, activity == nil, !masterPassword.isEmpty else { return }
        let password = masterPassword
        masterPassword = ""
        perform("正在解锁…") {
            try await self.vault.unlock(password)
            try Task.checkCancellation()
            self.phase = .ready
        }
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
        }
    }

    func select(_ id: UUID?) {
        let item = results?.first { $0.id == id }
        guard selected != item else { return }
        hide()
        selected = item
        notice = nil
        error = nil
    }

    func copyUsername(for item: BitwardenLogin) {
        guard phase == .ready, activity == nil, isActive(), !item.username.isEmpty,
              results?.contains(item) == true else { return }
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

    /// Only manual locking, an expired vault session or application exit revoke access.
    func lock() {
        cancelOperation()
        clearTransientState()
        clipboard.clearIfOwned()
        if phase == .checking { phase = .unavailable }
        if account != nil { phase = .locked }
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
