import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct TranslationShortcuts: Codable, Equatable {
    enum Action: String, CaseIterable { case capture = "截图翻译", selection = "划词翻译" }

    var capture = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(controlKey | optionKey), keyLabel: "S")
    var selection = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(controlKey | optionKey), keyLabel: "D")

    subscript(_ action: Action) -> AppGlobalShortcut {
        get { action == .capture ? capture : selection }
        set { if action == .capture { capture = newValue } else { selection = newValue } }
    }

    func conflict(_ shortcut: AppGlobalShortcut, for action: Action, global: AppGlobalShortcut?) -> String? {
        guard shortcut.hasActivationModifier else { return "请同时按下 ⌘、⌥ 或 ⌃ 中的至少一个键。" }
        if shortcut.opensLaunchpadInApp { return "该快捷键已用于应用内打开启动台。" }
        if let global, shortcut.usesSameKeys(as: global) { return "该快捷键已用于唤起寸空间。" }
        let other: Action = action == .capture ? .selection : .capture
        return shortcut.usesSameKeys(as: self[other]) ? "该快捷键已用于\(other.rawValue)。" : nil
    }
}

@MainActor
final class ScreenTranslationController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = ScreenTranslationController()
    static var captureShortcut: AppGlobalShortcut { shared.shortcuts.capture }
    static var selectionShortcut: AppGlobalShortcut { shared.shortcuts.selection }
    private static let shortcutsKey = "translation.shortcuts"
    private let defaults: UserDefaults
    @Published private(set) var shortcuts = TranslationShortcuts()

    private let captureKey = GlobalHotKeyManager(identifier: 2)
    private let selectionKey = GlobalHotKeyManager(identifier: 3)
    @Published private(set) var captureKeyAvailable = false
    @Published private(set) var selectionKeyAvailable = false
    @Published private(set) var isCapturing = false
    @Published private(set) var latest: ScreenTranslationJob?
    private var panel: TranslationPanel?
    private var hasStarted = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
        if let data = defaults.data(forKey: Self.shortcutsKey),
           let value = try? JSONDecoder().decode(TranslationShortcuts.self, from: data),
           TranslationShortcuts.Action.allCases.allSatisfy({ value.conflict(value[$0], for: $0, global: nil) == nil }) {
            shortcuts = value
        }
    }

    func setShortcut(_ shortcut: AppGlobalShortcut, for action: TranslationShortcuts.Action, global: AppGlobalShortcut) -> String? {
        if let conflict = shortcuts.conflict(shortcut, for: action, global: global) { return conflict }
        if let conflict = ToolShortcuts.shared.owner(shortcut) ?? ToolShortcuts.reserved(shortcut) {
            return "该快捷键已用于\(conflict)。"
        }
        let key = action == .capture ? captureKey : selectionKey
        if hasStarted {
            guard key.register(shortcut) else { return "该快捷键已被系统或其他应用占用。" }
            if action == .capture { captureKeyAvailable = true } else { selectionKeyAvailable = true }
        }
        shortcuts[action] = shortcut
        if let data = try? JSONEncoder().encode(shortcuts) { defaults.set(data, forKey: Self.shortcutsKey) }
        return nil
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        captureKey.action = { [weak self] in self?.capture() }
        selectionKey.action = { [weak self] in self?.readSelection() }
        registerShortcuts()
        NSApp.servicesProvider = self
    }

    func suspendShortcuts() {
        captureKey.suspend()
        selectionKey.suspend()
    }

    func registerShortcuts() {
        guard hasStarted else { return }
        captureKeyAvailable = ToolShortcuts.reserved(shortcuts.capture) == nil && captureKey.register(shortcuts.capture)
        selectionKeyAvailable = ToolShortcuts.reserved(shortcuts.selection) == nil && selectionKey.register(shortcuts.selection)
    }

    func capture() {
        guard !isCapturing else { return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            show(.init(error: "请在系统设置中允许寸空间录制屏幕，然后重新截图。也可以直接打开或粘贴截图。",
                       permissionSettings: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")))
            return
        }
        isCapturing = true
        let restoreMain = NSApp.isActive && NSApp.windows.contains {
            $0.identifier?.rawValue == "inchspace.mainWindow" && $0.isVisible && !$0.isMiniaturized
        }
        let restorePanel = panel?.isVisible == true
        panel?.orderOut(nil)
        if restoreMain { NSApp.hide(nil) }

        Task {
            var next: ScreenTranslationJob?
            do {
                if restoreMain || restorePanel { try await Task.sleep(for: .milliseconds(180)) }
                if let image = try await Self.captureRegion() { next = ScreenTranslationJob(image: image) }
            } catch {
                next = ScreenTranslationJob(error: "截图失败。\(error.localizedDescription)")
            }
            isCapturing = false
            if restoreMain { AppVisibilityController.shared.showMainWindow() }
            if let next { show(next) }
            else if restorePanel { reopen() }
        }
    }

    private static func captureRegion() async throws -> CGImage? {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let file = folder.appendingPathComponent("selection.png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-i", "-s", "-x", "-t", "png", file.path]
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in continuation.resume(returning: process.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        // Escape exits interactive screencapture without writing an image.
        if !files.fileExists(atPath: file.path), status == 0 || status == 1 { return nil }
        guard status == 0, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }

    func readSelection() {
        guard !isCapturing else { return }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(prompt) else {
            show(.init(error: "划词快捷键需要「辅助功能」权限。也可以选中英文，右键打开「服务 → 用寸空间翻译为中文」。",
                       permissionSettings: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")))
            return
        }
        var focused: CFTypeRef?
        var selected: CFTypeRef?
        let system = AXUIElementCreateSystemWide()
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
           AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXSelectedTextAttribute as CFString, &selected) == .success,
           let text = selected as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            show(.init(text: text))
        } else {
            show(.init(error: "没有读到选中的文字。请先选中英文，再按快捷键。如果当前应用不提供选区，可以用截图翻译。"))
        }
    }

    @objc(translateSelection:userData:error:)
    func translateSelection(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            error.pointee = "请先选中要翻译的英文。"
            return
        }
        guard !isCapturing else {
            error.pointee = "请先完成或取消当前截图。"
            return
        }
        show(.init(text: text))
    }

    func translate(text: String) {
        guard !isCapturing else { return }
        show(.init(text: text))
    }

    func translate(image: CGImage) {
        guard !isCapturing else { return }
        show(.init(image: image))
    }

    func translateClipboard() {
        let pasteboard = NSPasteboard.general
        if let image = NSImage(pasteboard: pasteboard), let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            show(.init(image: cgImage))
        } else if let text = pasteboard.string(forType: .string) {
            show(.init(text: text))
        } else {
            show(.init(error: "剪贴板里没有图片或文字。请先复制截图或英文。"))
        }
    }

    func openImage() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.image]
        picker.prompt = "翻译图片"
        picker.begin { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            guard let image = NSImage(contentsOf: url), let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                self?.show(.init(error: "无法读取这张图片，请尝试 PNG 或 JPEG 格式。"))
                return
            }
            self?.show(.init(image: cgImage))
        }
    }

    func reopen() {
        if let latest { show(latest) }
    }

    private func show(_ job: ScreenTranslationJob) {
        let panel = self.panel ?? TranslationPanel()
        self.panel = panel
        panel.delegate = self
        if latest !== job || panel.contentView == nil {
            panel.contentView = NSHostingView(rootView: ScreenTranslationResultView(job: job) { [weak self, weak job] in
                guard let self, let job else { return false }
                return latest === job && self.panel?.isVisible == true
            })
        }
        latest = job
        if !panel.isVisible { panel.positionNearPointer() }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        panel?.contentView = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let panel, let job = latest, job.phase == .ready else { return }
        // An AppKit menu can temporarily take focus. Wait for menu tracking to
        // finish before deciding whether the user actually left the result panel.
        RunLoop.main.perform(inModes: [.default]) { [weak self, weak panel, weak job] in
            MainActor.assumeIsolated {
                guard let panel, let job, self?.latest === job, !panel.isKeyWindow else { return }
                panel.orderOut(nil)
            }
        }
    }
}

private final class TranslationPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 470, height: 340),
                   styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "寸空间翻译"
        contentMinSize = NSSize(width: 360, height: 230)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    func positionNearPointer() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let area = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        setFrameOrigin(NSPoint(x: max(area.minX, min(mouse.x + 12, area.maxX - frame.width)),
                               y: max(area.minY, min(mouse.y - frame.height - 12, area.maxY - frame.height))))
    }

    override func cancelOperation(_ sender: Any?) { close() }
}
