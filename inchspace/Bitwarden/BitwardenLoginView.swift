import AppKit
import Carbon.HIToolbox
import SwiftTerm
import SwiftUI

struct BitwardenLoginView: View {
    let configuration: BitwardenLoginConfiguration
    let finished: @MainActor (Bool) -> Void
    @Environment(\.appearsActive) private var active

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("请按 Bitwarden CLI 的提示逐项输入，按回车确认。主密码会隐藏，邮箱和验证码可能显示在窗口中。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            LoginConsole(configuration: configuration) { finished($0) }
                .frame(maxWidth: .infinity).frame(height: 156)
                .accessibilityLabel("Bitwarden CLI 登录")
                .opacity(active ? 1 : 0).accessibilityHidden(!active)
                .overlay {
                    if !active { Label("返回此窗口继续登录", systemImage: "lock.fill").foregroundStyle(.white) }
                }
                .padding(12)
                .background(SwiftUI.Color(nsColor: LoginTerminal.surface), in: .rect(cornerRadius: 10))
        }
    }
}

/// A single interactive CLI login, outside TerminalSession and its history and AI features.
private struct LoginConsole: NSViewRepresentable {
    let configuration: BitwardenLoginConfiguration
    let finished: @MainActor (Bool) -> Void

    func makeCoordinator() -> LoginTransport { LoginTransport() }

    func makeNSView(context: Context) -> LoginTerminal {
        let terminal = LoginTerminal(frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                                     options: TerminalOptions(cursorStyle: .blinkBar, scrollback: 0))
        terminal.nativeBackgroundColor = LoginTerminal.surface
        terminal.nativeForegroundColor = .white
        terminal.optionAsMetaKey = false
        terminal.linkReporting = .none
        terminal.allowMouseReporting = false
        terminal.terminalDelegate = context.coordinator
        terminal.configuration = configuration
        terminal.finished = finished
        return terminal
    }

    func updateNSView(_ nsView: LoginTerminal, context: Context) {}

    static func dismantleNSView(_ nsView: LoginTerminal, coordinator: LoginTransport) {
        nsView.cancelLogin()
    }
}

/// SwiftTerm's local-process delegate grants OSC 52 access to the system clipboard.
/// Use the protocol's no-op clipboard defaults and forward only resize and direct input.
private final class LoginTransport: TerminalViewDelegate {
    func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        guard let terminal = source as? LoginTerminal, terminal.acceptsInput else { return }
        terminal.process.send(data: data)
    }

    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        (source as? LoginTerminal)?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }

    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {}
    func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
}

private final class LoginTerminal: LocalProcessTerminalView {
    static let surface = NSColor(calibratedWhite: 0.10, alpha: 1)
    var configuration: BitwardenLoginConfiguration?
    var finished: (@MainActor (Bool) -> Void)?
    private var receivedOutput = false
    private var secureInput = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { updateSecureInput(); return }
        guard let configuration else { return }
        self.configuration = nil
        for event in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: event, object: window)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.finished != nil, let window = self.window else { return }
            var environment = configuration.environment
            environment["TERM"] = "xterm-256color"
            self.startProcess(executable: configuration.executable.path, args: ["login", "--quiet"],
                              environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: "/")
            guard self.process.shellPid > 0 else { self.complete(false); return }
            window.makeFirstResponder(self)
        }
    }

    override var hasFocus: Bool { didSet { updateSecureInput() } }

    @objc private func windowChanged(_ notification: Notification) {
        if notification.name == NSWindow.willCloseNotification { cancelLogin() }
        else { updateSecureInput() }
    }

    private func updateSecureInput() {
        let needed = finished != nil && window?.isKeyWindow == true && hasFocus
        guard secureInput != needed else { return }
        if needed { secureInput = EnableSecureEventInput() == noErr }
        else { DisableSecureEventInput(); secureInput = false }
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        guard finished != nil else { return }
        super.dataReceived(slice: slice)
        receivedOutput = true
    }

    // Before the first prompt and between prompts, the PTY can still echo typed text.
    var acceptsInput: Bool {
        var attributes = termios()
        return finished != nil && receivedOutput && secureInput && window?.isKeyWindow == true && hasFocus && process.running &&
            tcgetattr(process.childfd, &attributes) == 0 && attributes.c_lflag & tcflag_t(ECHO) == 0
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(paste(_:)) && acceptsInput
    }

    override func paste(_ sender: Any) { if acceptsInput { super.paste(sender) } }
    override func copy(_ sender: Any) {}

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) { complete(exitCode == 0) }

    private func complete(_ success: Bool) {
        guard let finished else { return }
        clear()
        finished(success)
    }

    func cancelLogin() {
        guard finished != nil else { return }
        clear()
        let pid = process.shellPid
        guard pid > 0 else { return }
        if process.running { terminate() }
        // SwiftTerm removes its exit monitor on explicit termination. Reap this child ourselves.
        DispatchQueue.global().async {
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        }
    }

    private func clear() {
        finished = nil
        updateSecureInput()
        terminalDelegate = nil
        isHidden = true
        selectNone()
        unmarkText()
        getTerminal().resetToInitialState()
    }
}
