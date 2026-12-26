//
//  AppVisibilityController.swift
//  inchspace
//
//  主窗口、Dock、菜单栏与全局快捷键的唯一协调入口。
//

import AppKit
import Combine
import Foundation
import SwiftUI

enum AppVisibilityState: Equatable {
    case visible
    case hidden
    case background
}

enum WindowPositionPreference: String, Codable, CaseIterable, Identifiable {
    case lastPosition
    case screenCenter
    case nearPointer

    var id: String { rawValue }

    nonisolated var title: String {
        switch self {
        case .lastPosition: "上一次位置"
        case .screenCenter: "屏幕中央"
        case .nearPointer: "当前鼠标位置附近"
        }
    }
}

/// 可以安全地在多台 Mac 之间共享的用户偏好。
/// Dock、菜单栏和快捷键属于设备运行方式，刻意不包含在这里。
nonisolated struct PortableAppPreferences: Codable, Equatable {
    static let currentVersion = 1

    var version: Int = Self.currentVersion
    var hidesAfterOpen: Bool
    var windowPosition: WindowPositionPreference

    private enum CodingKeys: String, CodingKey {
        case version
        case hidesAfterOpen
        case windowPosition
    }

    init(
        version: Int = Self.currentVersion,
        hidesAfterOpen: Bool,
        windowPosition: WindowPositionPreference
    ) {
        self.version = version
        self.hidesAfterOpen = hidesAfterOpen
        self.windowPosition = windowPosition
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        hidesAfterOpen = try container.decodeIfPresent(Bool.self, forKey: .hidesAfterOpen) ?? true
        windowPosition = try container.decodeIfPresent(
            WindowPositionPreference.self,
            forKey: .windowPosition
        ) ?? .nearPointer
    }
}

@MainActor
final class AppWindowPreferences: ObservableObject {
    private enum Key {
        static let hidesAfterOpen = "window.hidesAfterOpen"
        static let showsDockIcon = "window.showsDockIcon"
        static let showsMenuBarIcon = "window.showsMenuBarIcon"
        static let position = "window.position"
        static let shortcut = "window.globalShortcut"
        static let shortcutOpensLaunchpad = "window.shortcutOpensLaunchpad"
    }

    @Published private(set) var hidesAfterOpen: Bool
    @Published private(set) var showsDockIcon: Bool
    @Published private(set) var showsMenuBarIcon: Bool
    @Published private(set) var position: WindowPositionPreference
    @Published private(set) var shortcut: AppGlobalShortcut
    @Published private(set) var shortcutOpensLaunchpad: Bool

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.hidesAfterOpen: true,
            Key.showsDockIcon: true,
            Key.showsMenuBarIcon: true,
            Key.position: WindowPositionPreference.lastPosition.rawValue,
            Key.shortcutOpensLaunchpad: true,
        ])
        hidesAfterOpen = defaults.bool(forKey: Key.hidesAfterOpen)
        showsDockIcon = defaults.bool(forKey: Key.showsDockIcon)
        showsMenuBarIcon = defaults.bool(forKey: Key.showsMenuBarIcon)
        shortcutOpensLaunchpad = defaults.bool(forKey: Key.shortcutOpensLaunchpad)
        position = WindowPositionPreference(rawValue: defaults.string(forKey: Key.position) ?? "")
            ?? .lastPosition
        if let data = defaults.data(forKey: Key.shortcut),
           let stored = try? JSONDecoder().decode(AppGlobalShortcut.self, from: data) {
            shortcut = stored
        } else {
            shortcut = .defaultShortcut
        }
    }

    var portablePreferences: PortableAppPreferences {
        PortableAppPreferences(
            hidesAfterOpen: hidesAfterOpen,
            windowPosition: position
        )
    }

    func setHidesAfterOpen(_ value: Bool) {
        guard hidesAfterOpen != value else { return }
        hidesAfterOpen = value
        defaults.set(value, forKey: Key.hidesAfterOpen)
    }

    func setShowsDockIcon(_ value: Bool) {
        showsDockIcon = value
        defaults.set(value, forKey: Key.showsDockIcon)
    }

    func setShowsMenuBarIcon(_ value: Bool) {
        showsMenuBarIcon = value
        defaults.set(value, forKey: Key.showsMenuBarIcon)
    }

    func setPosition(_ value: WindowPositionPreference) {
        guard position != value else { return }
        position = value
        defaults.set(value.rawValue, forKey: Key.position)
    }

    func setShortcut(_ value: AppGlobalShortcut) {
        shortcut = value
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: Key.shortcut)
        }
    }

    func setShortcutOpensLaunchpad(_ value: Bool) {
        shortcutOpensLaunchpad = value
        defaults.set(value, forKey: Key.shortcutOpensLaunchpad)
    }

    fileprivate func setInitialDestination(_ destination: SidebarDestination) {
        defaults.set(destination.rawValue, forKey: "navigation.destination")
    }

    /// 导入仅改变可迁移偏好，不触及当前设备的驻留方式和快捷键。
    func applyPortablePreferences(_ value: PortableAppPreferences) {
        hidesAfterOpen = value.hidesAfterOpen
        position = value.windowPosition
        defaults.set(value.hidesAfterOpen, forKey: Key.hidesAfterOpen)
        defaults.set(value.windowPosition.rawValue, forKey: Key.position)
    }

}

extension Notification.Name {
    static let inchspaceOpenSettings = Notification.Name("inchspace.openSettings")
}

@MainActor
final class AppVisibilityController: NSObject, ObservableObject {
    static let shared = AppVisibilityController(preferences: AppWindowPreferences())

    @Published private(set) var state: AppVisibilityState = .background
    @Published private(set) var shortcutRegistrationError: String?

    let preferences: AppWindowPreferences

    /// 仅当应用收藏可直接打开时，再按全局快捷键才隐藏窗口。
    var isLaunchpadActive = false

    private let hotKeyManager = GlobalHotKeyManager()
    private var preferenceChanges: AnyCancellable?
    private weak var mainWindow: NSWindow?
    var openSettingsWindow: (() -> Void)?
    private var openMainWindow: (() -> Void)?
    private var statusItem: NSStatusItem?
    var workspaceSources: WorkspaceSources?
    private var queuedNavigation: (() -> Void)?
    private let initializedWindows = NSHashTable<NSWindow>.weakObjects()
    private var hasStarted = false
    private var hasScheduledStateRefresh = false

    init(preferences: AppWindowPreferences) {
        self.preferences = preferences
        super.init()
        preferenceChanges = preferences.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        hotKeyManager.action = { [weak self] in
            self?.toggleFromGlobalShortcut()
        }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        observeApplicationVisibility()
        applyActivationPolicy()
        updateStatusItem()
        registerStoredShortcut()
        scheduleStateRefresh()
    }

    func registerMainWindow(_ window: NSWindow) {
        let isNewWindow = mainWindow !== window
        if let previousWindow = mainWindow, previousWindow !== window {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.willCloseNotification,
                object: previousWindow
            )
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didMiniaturizeNotification,
                object: previousWindow
            )
        }
        mainWindow = window
        if let navigation = queuedNavigation {
            queuedNavigation = nil
            DispatchQueue.main.async { navigation() }
        }
        if isNewWindow {
            let center = NotificationCenter.default
            center.addObserver(
                self,
                selector: #selector(windowBecameUnavailable),
                name: NSWindow.willCloseNotification,
                object: window
            )
            center.addObserver(
                self,
                selector: #selector(windowBecameUnavailable),
                name: NSWindow.didMiniaturizeNotification,
                object: window
            )
        }

        // SwiftUI may rebuild the representable that discovers this window.
        // Window configuration and initial positioning must nevertheless run
        // once per NSWindow object: writing its frame during a Window Server
        // drag makes the window jump back and can cancel the drag session.
        if !initializedWindows.allObjects.contains(where: { $0 === window }) {
            initializedWindows.add(window)
            window.identifier = NSUserInterfaceItemIdentifier("inchspace.mainWindow")
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.setFrameAutosaveName("inchspace.mainWindow")
            if !window.isVisible {
                applyInitialPosition(to: window)
            }
        }
        scheduleStateRefresh()
    }

    func registerWindowOpeningAction(_ action: @escaping () -> Void) {
        openMainWindow = action
    }

    var hasModalEditor: Bool { mainWindow?.attachedSheet != nil || NSApp.modalWindow != nil }

    /// 仅在导航视图尚未订阅通知时预设首页。已有窗口由导航视图确认未保存的更改。
    func prepareDestinationForNewWindow(_ destination: SidebarDestination) {
        guard mainWindow == nil else { return }
        preferences.setInitialDestination(destination)
    }

    func showMainWindow() {
        start()
        let wasVisible = mainWindow?.isVisible == true && !NSApp.isHidden
        NSApp.unhide(nil)

        if let window = mainWindow {
            if window.isMiniaturized {
                window.deminiaturize(nil)
                window.makeKeyAndOrderFront(nil)
            } else {
                show(window, animated: !wasVisible)
            }
        } else {
            openMainWindow?()
        }
        NSApp.activate(ignoringOtherApps: true)
        state = .visible
    }

    func showLaunchpad() {
        // 模态面板和文件选择器可能持有未完成的编辑，保留当前页面与焦点。
        if let panel = NSApp.modalWindow ?? (NSApp.keyWindow as? NSSavePanel) {
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            return
        }
        prepareDestinationForNewWindow(.workspace)
        showMainWindow()
        guard mainWindow?.attachedSheet == nil else { return }
        NotificationCenter.default.post(name: .inchspaceGoToTool, object: SidebarDestination.workspace)
    }

    private func navigate(_ action: @escaping () -> Void) {
        if hasModalEditor || NSApp.keyWindow is NSSavePanel {
            NSApp.activate(ignoringOtherApps: true)
            (NSApp.modalWindow ?? mainWindow?.attachedSheet ?? NSApp.keyWindow)?.makeKeyAndOrderFront(nil)
            return
        }
        let deliver = { [weak self] in
            guard let self, mainWindow != nil, !hasModalEditor, !(NSApp.keyWindow is NSSavePanel) else { return }
            action()
        }
        if mainWindow == nil { queuedNavigation = deliver; showMainWindow() }
        else { showMainWindow(); DispatchQueue.main.async { deliver() } }
    }

    func review(_ target: WorkspaceEntry.Target, pending: Bool = false, petQuery: String? = nil,
                settingsAction: ToolSettingsRequest.Action? = nil) {
        navigate { [weak self] in
            if case let .tool(page) = target, let settingsAction {
                WorkspaceRoute.request(page) { ToolSettingsRequest.shared.action = settingsAction }
                return
            }
            if target == .tool(.desktopPet), let petQuery {
                WorkspaceRoute.request(.desktopPet) { PetSettingsRequest.shared.query = petQuery }
                return
            }
            guard pending, let sources = self?.workspaceSources else { WorkspaceRoute.review(target); return }
            var route = sources.route(to: target)
            route.isStillValid = { sources.isPending(target) }
            NotificationCenter.default.post(name: .inchspaceGoToTool, object: route)
        }
    }

    func openSearch() {
        navigate { NotificationCenter.default.post(name: .inchspaceShowToolSearch, object: nil) }
    }

    func hide() {
        guard !NSApp.isHidden else { return }
        NSApp.hide(nil)
        state = .hidden
    }

    func minimizeAfterSuccessfulOpen(_ destination: LaunchpadOpenService.OpenedDestination) {
        guard preferences.hidesAfterOpen, !destination.isCurrentApplication,
              let window = mainWindow, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        window.miniaturize(nil)
        scheduleStateRefresh()
    }

    func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        openSettingsWindow?()
    }

    func setHidesAfterOpen(_ value: Bool) {
        preferences.setHidesAfterOpen(value)
    }

    var requiresVisibleIcon: Bool {
        shortcutRegistrationError != nil && hotKeyManager.registeredShortcut == nil
    }

    func setShowsDockIcon(_ value: Bool) {
        guard value || !requiresVisibleIcon || preferences.showsMenuBarIcon else { return }
        preferences.setShowsDockIcon(value)
        applyActivationPolicy()
    }

    func setShowsMenuBarIcon(_ value: Bool) {
        guard value || !requiresVisibleIcon || preferences.showsDockIcon else { return }
        preferences.setShowsMenuBarIcon(value)
        updateStatusItem()
    }

    func setWindowPosition(_ value: WindowPositionPreference) {
        preferences.setPosition(value)
    }

    @discardableResult
    func setGlobalShortcut(_ shortcut: AppGlobalShortcut) -> Bool {
        guard shortcut.hasActivationModifier else {
            shortcutRegistrationError = "请同时按下 ⌘、⌥ 或 ⌃ 中的至少一个键。"
            return false
        }
        // Recording suspends our other hotkeys, so Carbon alone cannot detect these conflicts.
        if let conflict = shortcut.reservedAction ?? ToolShortcuts.shared.owner(shortcut) ?? ToolShortcuts.reserved(shortcut) {
            shortcutRegistrationError = "该快捷键已用于\(conflict)，请选择其他组合"
            return false
        }
        guard hotKeyManager.register(shortcut) else {
            shortcutRegistrationError = "该快捷键可能已被系统或其他应用占用"
            return false
        }
        preferences.setShortcut(shortcut)
        shortcutRegistrationError = nil
        return true
    }

    func beginShortcutRecording() {
        // 防止录入当前组合时同时触发全局唤起动作。
        hotKeyManager.suspend()
        ScreenTranslationController.shared.suspendShortcuts()
        ToolShortcuts.shared.suspend()
    }

    func endShortcutRecording() {
        registerStoredShortcut()
        ScreenTranslationController.shared.registerShortcuts()
        ToolShortcuts.shared.resume()
    }

    enum ShortcutAction { case hide, showWindow, showLaunchpad }

    func shortcutAction(isMainWindowFrontmost: Bool) -> ShortcutAction {
        if preferences.shortcutOpensLaunchpad {
            return isMainWindowFrontmost && isLaunchpadActive ? .hide : .showLaunchpad
        }
        return isMainWindowFrontmost ? .hide : .showWindow
    }

    private func toggleFromGlobalShortcut() {
        let frontmost = NSApp.isActive && !NSApp.isHidden && NSApp.modalWindow == nil
            && mainWindow?.isVisible == true && mainWindow?.isMiniaturized == false
            && mainWindow?.isKeyWindow == true && mainWindow?.attachedSheet == nil
        switch shortcutAction(isMainWindowFrontmost: frontmost) {
        case .hide: hide()
        case .showWindow: showMainWindow()
        case .showLaunchpad: showLaunchpad()
        }
    }

    func registerStoredShortcut() {
        // Apply the same conflict check on upgrade as when recording a new key.
        let shortcut = preferences.shortcut
        if !shortcut.hasActivationModifier {
            shortcutRegistrationError = "为避免影响正常输入，\(shortcut.displayName) 未启用。请录制包含 ⌘、⌥ 或 ⌃ 的快捷键。"
        } else if let conflict = shortcut.reservedAction ?? ToolShortcuts.reserved(shortcut) {
            shortcutRegistrationError = "\(shortcut.displayName) 已用于\(conflict)，请修改全局快捷键"
        } else if !hotKeyManager.register(shortcut) {
            shortcutRegistrationError = "该快捷键可能已被系统或其他应用占用"
        } else {
            shortcutRegistrationError = nil
            return
        }
        if requiresVisibleIcon {
            if !preferences.showsDockIcon && !preferences.showsMenuBarIcon {
                preferences.setShowsMenuBarIcon(true)
                updateStatusItem()
            }
            shortcutRegistrationError?.append("。请保留 Dock 或菜单栏图标以便唤起窗口。")
        }
    }

    private func applyActivationPolicy() {
        let policy: NSApplication.ActivationPolicy = preferences.showsDockIcon ? .regular : .accessory
        NSApp.setActivationPolicy(policy)
    }

    private func updateStatusItem() {
        if preferences.showsMenuBarIcon {
            if statusItem == nil { statusItem = makeStatusItem() }
        } else if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let menuBarImage = NSImage(named: "MenuBarIcon")
            menuBarImage?.isTemplate = true
            menuBarImage?.size = NSSize(width: 18, height: 18)
            button.image = menuBarImage
            button.imageScaling = .scaleProportionallyDown
            button.imagePosition = .imageOnly
            button.toolTip = "\(applicationName) · 单击打开启动台，右键显示菜单"
            button.setAccessibilityLabel("\(applicationName) 启动台")
            button.target = self
            button.action = #selector(statusButtonPressed(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        return item
    }

    static func shouldShowStatusMenu(for event: NSEvent?) -> Bool {
        event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
    }

    @objc private func statusButtonPressed(_ button: NSStatusBarButton) {
        if Self.shouldShowStatusMenu(for: NSApp.currentEvent) {
            let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
            makeStatusMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: bottom), in: button)
        } else {
            showLaunchpad()
        }
    }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        let title = NSMenuItem(title: applicationName, action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())
        menu.addItem(withTitle: "启动台", action: #selector(statusOpenLaunchpad), keyEquivalent: "")
        menu.addItem(withTitle: "打开窗口", action: #selector(statusOpenWindow), keyEquivalent: "")
        menu.addItem(withTitle: "搜索工具和资源…", action: #selector(statusSearch), keyEquivalent: "")
        menu.addItem(withTitle: "密码库快速查询…", action: #selector(statusVault), keyEquivalent: "")
        appendQuickActions(to: menu)
        let wake = TemporaryWake.shared
        wake.checkDeadline()
        if let session = wake.session, wake.failure != .expired {
            let action = wake.failure == .stop ? "重试提前结束" : "提前结束"
            let item = menu.addItem(
                withTitle: "保持唤醒至 \(wake.endLabel(for: session)) · \(action)",
                action: #selector(statusStopTemporaryWake(_:)),
                keyEquivalent: ""
            )
            item.representedObject = session.id
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "截图翻译…", action: #selector(statusTranslateScreen), keyEquivalent: "")
        menu.addItem(withTitle: "翻译选中的英文", action: #selector(statusTranslateSelection), keyEquivalent: "")
        menu.addItem(withTitle: "设置…", action: #selector(statusOpenSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(statusQuit), keyEquivalent: "q")
        for menuItem in menu.items where menuItem.action != nil {
            menuItem.target = self
        }
        return menu
    }

    @objc private func statusOpenLaunchpad() {
        showLaunchpad()
    }

    @objc private func statusSearch() { openSearch() }
    @objc private func statusVault() { BitwardenQuickPanel.shared.toggle() }

    @objc private func statusStopTemporaryWake(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        TemporaryWake.shared.stop(id)
    }

    @objc private func statusOpenWindow() {
        showMainWindow()
    }

    @objc private func statusTranslateScreen() {
        ScreenTranslationController.shared.capture()
    }

    @objc private func statusTranslateSelection() {
        ScreenTranslationController.shared.readSelection()
    }

    @objc private func statusOpenSettings() {
        openSettings()
    }

    @objc private func statusQuit() {
        NSApp.terminate(nil)
    }

    private var applicationName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "inchspace"
    }

    private func observeApplicationVisibility() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(applicationDidHide),
            name: NSApplication.didHideNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidUnhide),
            name: NSApplication.didUnhideNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    @objc private func windowBecameUnavailable(_ notification: Notification) {
        scheduleStateRefresh()
    }

    @objc private func applicationDidHide(_ notification: Notification) {
        scheduleStateRefresh()
    }

    @objc private func applicationDidUnhide(_ notification: Notification) {
        scheduleStateRefresh()
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        scheduleStateRefresh()
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        scheduleStateRefresh()
    }

    /// AppKit can deliver window and application notifications while SwiftUI is
    /// reconciling a view tree. Coalesce those notifications and publish after
    /// the current update pass has completed.
    private func scheduleStateRefresh() {
        guard !hasScheduledStateRefresh else { return }
        hasScheduledStateRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasScheduledStateRefresh = false
            self.refreshState()
        }
    }

    private func refreshState() {
        let newState: AppVisibilityState
        if NSApp.isHidden {
            newState = .hidden
        } else if NSApp.isActive,
                  mainWindow?.isVisible == true,
                  mainWindow?.isMiniaturized == false {
            newState = .visible
        } else {
            newState = .background
        }
        guard state != newState else { return }
        state = newState
    }

    private func show(_ window: NSWindow, animated: Bool) {
        guard animated else {
            window.makeKeyAndOrderFront(nil)
            return
        }
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    /// Position is an initialization policy, not persistent layout state. After
    /// this one call, the Window Server owns the user's dragged frame.
    private func applyInitialPosition(to window: NSWindow) {
        switch preferences.position {
        case .lastPosition:
            _ = window.setFrameUsingName("inchspace.mainWindow")
        case .screenCenter:
            window.center()
        case .nearPointer:
            let pointer = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
                ?? NSScreen.main
            guard let visibleFrame = screen?.visibleFrame else { return }
            let insetFrame = visibleFrame.insetBy(dx: 12, dy: 12)
            let size = window.frame.size
            let proposed = CGPoint(
                x: pointer.x - size.width / 2,
                y: pointer.y - size.height / 2
            )
            let maximumX = max(insetFrame.minX, insetFrame.maxX - size.width)
            let maximumY = max(insetFrame.minY, insetFrame.maxY - size.height)
            window.setFrameOrigin(CGPoint(
                x: min(max(proposed.x, insetFrame.minX), maximumX),
                y: min(max(proposed.y, insetFrame.minY), maximumY)
            ))
        }
    }
}

/// SwiftUI 的 Window 不暴露 NSWindow；用一个不可见视图只做一次桥接。
struct MainWindowBridge: NSViewRepresentable {
    @ObservedObject var controller: AppVisibilityController

    func makeNSView(context: Context) -> NSView {
        MainWindowRegistrationView { [weak controller] window in
            controller?.registerMainWindow(window)
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let registrationView = nsView as? MainWindowRegistrationView else { return }
        registrationView.onWindowChanged = { [weak controller] window in
            controller?.registerMainWindow(window)
        }
    }
}

/// Reports an attachment when AppKit actually moves the bridge into a window.
/// Unlike `updateNSView`, this is not called for unrelated SwiftUI state changes.
final class MainWindowRegistrationView: NSView {
    var onWindowChanged: (NSWindow) -> Void
    private weak var registeredWindow: NSWindow?

    init(onWindowChanged: @escaping (NSWindow) -> Void) {
        self.onWindowChanged = onWindowChanged
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, registeredWindow !== window else { return }
        registeredWindow = window
        onWindowChanged(window)
    }
}

/// 保存 SwiftUI 的 openWindow 动作，使关闭主窗口后仍可通过热键重新创建窗口。
struct WindowOpeningBridge: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var controller: AppVisibilityController

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                controller.openSettingsWindow = { openSettings() }
                controller.registerWindowOpeningAction {
                    openWindow(id: "main")
                }
            }
    }
}

enum AppInstancePolicy {
    static func precedes(
        launchDate: Date?, processIdentifier: pid_t,
        currentLaunchDate: Date?, currentProcessIdentifier: pid_t
    ) -> Bool {
        if let launchDate, let currentLaunchDate, launchDate != currentLaunchDate {
            return launchDate < currentLaunchDate
        }
        return processIdentifier < currentProcessIdentifier
    }
}

@MainActor
final class InchspaceApplicationDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var isDuplicateInstance = false
    @Published private(set) var presentsWorkspace = false
    private var checkingTermination = false
    private var runnerStartup: Task<Void, Never>?
    private var xenStartup: Task<Void, Never>?
    // Closing the main window leaves the menu bar and running work alive. Reopening it
    // must reuse the same processes, watchers and resource identities.
    private(set) lazy var aiChat = AIChatStore()
    private(set) lazy var repository = LaunchpadRepository()
    private(set) lazy var serverManager = ServerManager()
    private(set) lazy var environmentService = EnvironmentVariableService()
    private(set) lazy var pageCounts = AIChatPageCounts()
    private(set) lazy var runnerStore = RunnerStore()
    private(set) lazy var fileSyncStore = FileSyncStore()
    private(set) lazy var pythonStore = PythonEnvironmentStore()
    private(set) lazy var projects = ProjectStore(runner: runnerStore)
    private(set) lazy var xenStore = XenStore()
    private(set) lazy var terminalManager = TerminalManager()
    private(set) lazy var remoteFiles = RemoteFileWorkspace(
        recoveryDirectory: NSClassFromString("XCTestCase") == nil ? TransferRecoveryStore.applicationDirectory : nil
    )

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        // XCTest runs inside the application host and must not redirect to an installed copy.
        guard NSClassFromString("XCTestCase") == nil,
              let identifier = Bundle.main.bundleIdentifier else { return }
        let current = NSRunningApplication.current
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter {
                !$0.isTerminated && $0.processIdentifier != current.processIdentifier
                    && AppInstancePolicy.precedes(
                        launchDate: $0.launchDate, processIdentifier: $0.processIdentifier,
                        currentLaunchDate: current.launchDate,
                        currentProcessIdentifier: current.processIdentifier
                    )
            }
            .sorted {
                AppInstancePolicy.precedes(
                    launchDate: $0.launchDate, processIdentifier: $0.processIdentifier,
                    currentLaunchDate: $1.launchDate, currentProcessIdentifier: $1.processIdentifier
                )
            }
            .first
        guard let existing else { return }
        isDuplicateInstance = true
        if let url = existing.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
                Task { @MainActor in NSApp.terminate(nil) }
            }
        } else {
            existing.activate(options: [.activateAllWindows])
            NSApp.terminate(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !isDuplicateInstance, NSClassFromString("XCTestCase") == nil, !presentsWorkspace else { return }
        presentsWorkspace = true
        runnerStore.pythonStore = pythonStore
        _ = environmentService.reloadEnvironment()
        fileSyncStore.start(manager: serverManager)
        // App-level tasks outlive the window that presented the workspace at launch.
        runnerStartup = Task { [runnerStore] in await runnerStore.bootstrap() }
        xenStartup = Task { [xenStore] in await xenStore.restoreConnections() }
        AppVisibilityController.shared.start()
        ScreenTranslationController.shared.start()
        ToolShortcuts.shared.start()
        NetworkHealthStore.shared.start()
        MacCloudModel.shared.restore()
        DesktopPetController.shared.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard presentsWorkspace, !checkingTermination else { return }
        MacCloudModel.shared.applicationBecameActive()
        guard xenStore.configurationError != nil else { return }
        xenStore.retryConfiguration()
        guard xenStore.configurationError == nil else { return }
        xenStartup = Task { [xenStore] in await xenStore.restoreConnections() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard presentsWorkspace else { return false }
        AppVisibilityController.shared.showMainWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard presentsWorkspace else { return .terminateNow }
        guard !checkingTermination else { return .terminateLater }
        checkingTermination = true
        fileSyncStore.beginTerminationCheck()
        Task {
            var shouldQuit = false
            defer {
                if !shouldQuit { fileSyncStore.cancelTerminationCheck() }
                checkingTermination = false
                sender.reply(toApplicationShouldTerminate: shouldQuit)
            }
            var operations = await remoteFiles.pendingOperations()
            if !fileSyncStore.running.isEmpty {
                operations.append("\(fileSyncStore.running.count) 个文件同步任务正在运行，退出将中断本次同步。")
            }
            if runnerStore.temporaryRunCount > 0 {
                operations.append("\(runnerStore.temporaryRunCount) 个临时命令任务将停止。")
            }
            if let notice = projects.terminationNotice { operations.append(notice) }
            let jobs = terminalManager.activeTaskCount
            if terminalManager.preferences.confirmBeforeClosing, jobs > 0 {
                operations.insert("\(jobs) 个终端前台任务或 SSH 连接仍在运行。", at: 0)
            }
            if !operations.isEmpty {
                let alert = NSAlert()
                alert.messageText = "要中断当前操作并退出寸空间吗？"
                alert.informativeText = operations.joined(separator: "\n")
                alert.addButton(withTitle: "取消退出")
                alert.addButton(withTitle: "仍然退出")
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            await aiChat.prepareForTermination()
            if let error = aiChat.writes.error {
                let alert = NSAlert()
                alert.messageText = "本地对话记录无法保存"
                alert.informativeText = error + "\n退出会丢失尚未写入的更改。"
                alert.addButton(withTitle: "取消退出")
                alert.addButton(withTitle: "仍然退出")
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            runnerStartup?.cancel()
            xenStartup?.cancel()
            projects.beginTermination()
            repository.saveImmediately()
            async let synced = fileSyncStore.prepareForTermination()
            async let stopped: Void = runnerStore.prepareForTermination()
            await remoteFiles.prepareForTermination()
            let syncFinished = await synced
            await stopped
            let projectIssues = await projects.finishTermination()
            if !projectIssues.isEmpty {
                let alert = NSAlert()
                alert.messageText = "部分项目容器可能仍在运行"
                alert.informativeText = projectIssues.joined(separator: "\n")
                alert.addButton(withTitle: "退出")
                alert.runModal()
            }
            if remoteFiles.hasPendingShutdownWork || !syncFinished {
                let alert = NSAlert()
                alert.messageText = "部分文件操作未能在 4 秒内完成收尾"
                alert.informativeText = "部分文件的最终状态无法确认。下次打开时请核对同步目录和传输记录。"
                alert.addButton(withTitle: "退出")
                alert.runModal()
            }
            shouldQuit = true
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard presentsWorkspace else { return }
        TemporaryWake.shared.prepareForTermination()
        terminalManager.sessions.forEach { $0.terminate() }
        ToolShortcuts.shared.suspend()
        BitwardenQuickPanel.shared.close()
        ScreenTranslationController.shared.suspendShortcuts()
        NetworkHealthStore.shared.stop()
        MacCloudModel.shared.stop(disable: false)
        DesktopPetController.shared.prepareForTermination()
    }
}
