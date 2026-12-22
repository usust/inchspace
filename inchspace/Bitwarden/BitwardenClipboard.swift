import AppKit
import LocalAuthentication

@MainActor
final class BitwardenLifecycleObserver: NSObject {
    private let onSuspend: @MainActor () -> Void
    private let onTerminate: @MainActor () -> Void
    private let onResume: (@MainActor () -> Void)?

    init(onSuspend: @escaping @MainActor () -> Void, onResume: (@MainActor () -> Void)? = nil,
         onTerminate: (@MainActor () -> Void)? = nil) {
        self.onSuspend = onSuspend
        self.onResume = onResume
        self.onTerminate = onTerminate ?? onSuspend
        super.init()
        let clear = #selector(clearOnSuspendOrExit(_:))
        NotificationCenter.default.addObserver(self, selector: clear, name: NSApplication.willTerminateNotification, object: nil)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: clear, name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: clear, name: .init("com.apple.screenIsLocked"),
                                                            object: nil, suspensionBehavior: .deliverImmediately)
        if onResume != nil {
            let resume = #selector(resumeIfVisible)
            for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
                NotificationCenter.default.addObserver(self, selector: resume, name: name, object: nil)
            }
            for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.screensDidWakeNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(self, selector: resume, name: name, object: nil)
            }
            DistributedNotificationCenter.default().addObserver(self, selector: resume, name: .init("com.apple.screenIsUnlocked"),
                                                                object: nil, suspensionBehavior: .deliverImmediately)
        }
    }

    isolated deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func clearOnSuspendOrExit(_ notification: Notification) {
        if notification.name == NSApplication.willTerminateNotification { onTerminate() }
        else { onSuspend() }
    }

    @objc private func resumeIfVisible(_ notification: Notification) { onResume?() }
}

@MainActor
final class BitwardenClipboard {
    static let shared = BitwardenClipboard(board: .general)

    private let board: NSPasteboard
    private let lifetime: Duration
    private var ownedChange: Int?
    private var expiry: Task<Void, Never>?
    private var lifecycleObserver: BitwardenLifecycleObserver?

    init(board: NSPasteboard, lifetime: Duration = .seconds(30)) {
        self.board = board
        self.lifetime = lifetime
        lifecycleObserver = BitwardenLifecycleObserver(onSuspend: { [weak self] in self?.clearIfOwned() })
    }

    func copy(_ value: String) -> Bool {
        let item = NSPasteboardItem()
        guard !value.isEmpty,
              item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")),
              item.setString(value, forType: .string) else { return false }

        expiry?.cancel()
        let change = board.prepareForNewContents(with: .currentHostOnly)
        ownedChange = change
        guard board.writeObjects([item]), board.changeCount == change else {
            clearIfOwned()
            return false
        }
        // Keep the cleanup alive independently of the panel, without retaining the copied value.
        expiry = Task { [self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            guard !Task.isCancelled, ownedChange == change else { return }
            clearIfOwned()
        }
        return true
    }

    func clearIfOwned() {
        expiry?.cancel()
        expiry = nil
        guard let change = ownedChange else { return }
        ownedChange = nil
        if board.changeCount == change { board.clearContents() }
    }
}

@MainActor
final class BitwardenDeviceAuth {
    private var active: LAContext?
    private let evaluate: @MainActor (LAContext) async -> Bool

    init(evaluate: @escaping @MainActor (LAContext) async -> Bool = { context in
        (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "查看或复制所选的 Bitwarden 密码")) == true
    }) {
        self.evaluate = evaluate
    }

    func authenticate() async -> Bool {
        guard active == nil, !Task.isCancelled else { return false }
        let request = LAContext()
        active = request
        defer { if active === request { cancel() } }
        let allowed = await withTaskCancellationHandler {
            await evaluate(request)
        } onCancel: {
            request.invalidate()
        }
        return allowed && !Task.isCancelled && active === request
    }

    func cancel() {
        active?.invalidate()
        active = nil
    }
}
