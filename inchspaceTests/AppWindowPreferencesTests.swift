import AppKit
import Carbon.HIToolbox
import XCTest
@testable import inchspace

@MainActor
final class AppWindowPreferencesTests: XCTestCase {
    func testShiftAloneNeverCapturesOrdinaryTypingEvenAfterUpgrade() throws {
        func shortcut(_ flags: NSEvent.ModifierFlags) throws -> AppGlobalShortcut? {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "A", charactersIgnoringModifiers: "a",
                isARepeat: false, keyCode: UInt16(kVK_ANSI_A)))
            return AppGlobalShortcut.from(event)
        }
        XCTAssertNil(try shortcut([]))
        XCTAssertNil(try shortcut([.shift, .capsLock]))
        XCTAssertEqual(try shortcut([.option, .shift])?.displayName, "⌥⇧ A")
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults))
        let stored = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(shiftKey), keyLabel: "A")
        XCTAssertFalse(controller.setGlobalShortcut(stored))
        XCTAssertEqual(controller.preferences.shortcut, .defaultShortcut)
        controller.preferences.setShortcut(stored)
        controller.registerStoredShortcut()
        XCTAssertTrue(controller.requiresVisibleIcon)
        XCTAssertTrue(controller.shortcutRegistrationError?.contains("正常输入") == true)
    }

    func testNewPreferencesUseLauncherFriendlyDefaults() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = AppWindowPreferences(defaults: defaults)

        XCTAssertTrue(preferences.hidesAfterOpen)
        XCTAssertTrue(preferences.showsDockIcon)
        XCTAssertTrue(preferences.showsMenuBarIcon)
        XCTAssertEqual(preferences.position, .lastPosition)
        XCTAssertEqual(preferences.shortcut, .defaultShortcut)
        XCTAssertTrue(preferences.shortcutOpensLaunchpad)
        XCTAssertEqual(preferences.shortcut.displayName, "⌥ Space")
    }

    func testPreferencesPersistWithoutTouchingLaunchpadData() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let customShortcut = AppGlobalShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: UInt32(cmdKey | shiftKey),
            keyLabel: "K"
        )

        let first = AppWindowPreferences(defaults: defaults)
        first.setHidesAfterOpen(false)
        first.setShowsDockIcon(false)
        first.setShowsMenuBarIcon(false)
        first.setPosition(.screenCenter)
        first.setShortcut(customShortcut)
        first.setShortcutOpensLaunchpad(false)

        let reloaded = AppWindowPreferences(defaults: defaults)
        XCTAssertFalse(reloaded.hidesAfterOpen)
        XCTAssertFalse(reloaded.showsDockIcon)
        XCTAssertFalse(reloaded.showsMenuBarIcon)
        XCTAssertEqual(reloaded.position, .screenCenter)
        XCTAssertEqual(reloaded.shortcut, customShortcut)
        XCTAssertFalse(reloaded.shortcutOpensLaunchpad)
        XCTAssertEqual(reloaded.shortcut.displayName, "⇧⌘ K")
    }

    func testShortcutOnlyHidesWhenApplicationFavoritesAreAlreadyInFront() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults))

        XCTAssertEqual(controller.shortcutAction(isMainWindowFrontmost: true), .showLaunchpad)
        XCTAssertEqual(controller.shortcutAction(isMainWindowFrontmost: false), .showLaunchpad)
        controller.isLaunchpadActive = true
        XCTAssertEqual(controller.shortcutAction(isMainWindowFrontmost: false), .showLaunchpad)
        XCTAssertEqual(controller.shortcutAction(isMainWindowFrontmost: true), .hide)

        controller.preferences.setShortcutOpensLaunchpad(false)
        controller.isLaunchpadActive = false
        XCTAssertEqual(controller.shortcutAction(isMainWindowFrontmost: true), .hide)
        XCTAssertEqual(controller.shortcutAction(isMainWindowFrontmost: false), .showWindow)
    }

    func testMenuBarPrimaryClickLaunchesAndSecondaryClickKeepsTheMenu() throws {
        func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags,
                                              timestamp: 0, windowNumber: 0, context: nil,
                                              eventNumber: 1, clickCount: 1, pressure: 0))
        }
        XCTAssertFalse(AppVisibilityController.shouldShowStatusMenu(for: try click(.leftMouseUp)))
        XCTAssertFalse(AppVisibilityController.shouldShowStatusMenu(for: nil))
        XCTAssertTrue(AppVisibilityController.shouldShowStatusMenu(for: try click(.rightMouseUp)))
        XCTAssertTrue(AppVisibilityController.shouldShowStatusMenu(for: try click(.leftMouseUp, .control)))
    }

    func testRecordingDoesNotOverrideLaunchpadOrTranslationCommands() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults))
        let launchpad = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(cmdKey | shiftKey), keyLabel: "l")
        for shortcut in [launchpad, ScreenTranslationController.captureShortcut, ScreenTranslationController.selectionShortcut] {
            XCTAssertNotNil(shortcut.reservedAction)
            guard shortcut.reservedAction != nil else { continue }
            XCTAssertFalse(controller.setGlobalShortcut(shortcut))
            XCTAssertEqual(controller.preferences.shortcut, .defaultShortcut)
        }
        XCTAssertNil(AppGlobalShortcut.defaultShortcut.reservedAction)
    }

    func testStoredConflictKeepsTheLastVisibleEntryAndDoesNotRewriteTheShortcut() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = AppWindowPreferences(defaults: defaults)
        let shortcut = ScreenTranslationController.captureShortcut
        preferences.setShortcut(shortcut)
        preferences.setShowsDockIcon(false)
        let controller = AppVisibilityController(preferences: preferences)
        controller.registerStoredShortcut()
        XCTAssertTrue(controller.requiresVisibleIcon)
        XCTAssertTrue(controller.shortcutRegistrationError?.contains("截图翻译") == true)
        controller.setShowsMenuBarIcon(false)
        XCTAssertTrue(preferences.showsMenuBarIcon)
        preferences.setShowsDockIcon(true)
        preferences.setShowsMenuBarIcon(false)
        controller.setShowsDockIcon(false)
        XCTAssertTrue(preferences.showsDockIcon)
        XCTAssertEqual(AppWindowPreferences(defaults: defaults).shortcut, shortcut)
    }

    func testUpgradeDoesNotRegisterAStoredToolCommandAsAGlobalKey() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = AppWindowPreferences(defaults: defaults)
        let key = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(cmdKey), keyLabel: "D")
        preferences.setShortcut(key)
        let controller = AppVisibilityController(preferences: preferences)
        controller.registerStoredShortcut()
        XCTAssertTrue(controller.requiresVisibleIcon)
        XCTAssertTrue(controller.shortcutRegistrationError?.contains("已用于") == true)
        XCTAssertEqual(AppWindowPreferences(defaults: defaults).shortcut, key)
    }

    func testRecreatingWindowFromLaunchpadPreservesCustomShortcutAndSavedCategory() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(SidebarDestination.terminal.rawValue, forKey: "navigation.destination")
        defaults.set(LaunchItemCategory.website.rawValue, forKey: "launchpad.category")
        let shortcut = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | shiftKey), keyLabel: "K")
        AppWindowPreferences(defaults: defaults).setShortcut(shortcut)

        let preferences = AppWindowPreferences(defaults: defaults)
        XCTAssertTrue(preferences.shortcutOpensLaunchpad)
        XCTAssertEqual(defaults.string(forKey: "navigation.destination"), SidebarDestination.terminal.rawValue)
        AppVisibilityController(preferences: preferences).prepareDestinationForNewWindow(.workspace)

        XCTAssertEqual(defaults.string(forKey: "navigation.destination"), SidebarDestination.workspace.rawValue)
        XCTAssertEqual(defaults.string(forKey: "launchpad.category"), LaunchItemCategory.website.rawValue)
        XCTAssertEqual(preferences.shortcut, shortcut)
    }

    func testToolMenuOnlyPreselectsDestinationWhenCreatingMainWindow() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults))
        controller.prepareDestinationForNewWindow(.environmentVariables)
        XCTAssertEqual(defaults.string(forKey: "navigation.destination"), SidebarDestination.environmentVariables.rawValue)

        let window = MiniaturizationWindow()
        controller.registerMainWindow(window)
        defer { window.close() }
        controller.prepareDestinationForNewWindow(.radixCalculator)
        XCTAssertEqual(defaults.string(forKey: "navigation.destination"), SidebarDestination.environmentVariables.rawValue)
    }

    func testApplyingPortablePreferencesKeepsDeviceSpecificSettings() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let localShortcut = AppGlobalShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            modifiers: UInt32(cmdKey | shiftKey),
            keyLabel: "K"
        )
        let preferences = AppWindowPreferences(defaults: defaults)
        preferences.setShowsDockIcon(false)
        preferences.setShowsMenuBarIcon(false)
        preferences.setShortcut(localShortcut)
        preferences.setShortcutOpensLaunchpad(false)

        preferences.applyPortablePreferences(
            PortableAppPreferences(
                hidesAfterOpen: false,
                windowPosition: .screenCenter
            )
        )

        XCTAssertFalse(preferences.hidesAfterOpen)
        XCTAssertEqual(preferences.position, .screenCenter)
        XCTAssertFalse(preferences.showsDockIcon)
        XCTAssertFalse(preferences.showsMenuBarIcon)
        XCTAssertEqual(preferences.shortcut, localShortcut)
        XCTAssertFalse(preferences.shortcutOpensLaunchpad)

        let reloaded = AppWindowPreferences(defaults: defaults)
        XCTAssertFalse(reloaded.hidesAfterOpen)
        XCTAssertEqual(reloaded.position, .screenCenter)
        XCTAssertFalse(reloaded.showsDockIcon)
        XCTAssertFalse(reloaded.showsMenuBarIcon)
        XCTAssertEqual(reloaded.shortcut, localShortcut)
        XCTAssertFalse(reloaded.shortcutOpensLaunchpad)
    }

    func testLegacySyncSettingsAreNotUsedOrUpdated() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "iCloudDriveSyncEnabled")
        let oldDate = Date(timeIntervalSince1970: 100)
        defaults.set(oldDate, forKey: "window.syncedPreferencesModifiedAt")
        let preferences = AppWindowPreferences(defaults: defaults)
        preferences.setHidesAfterOpen(false)
        preferences.setPosition(.screenCenter)
        XCTAssertEqual(defaults.object(forKey: "window.syncedPreferencesModifiedAt") as? Date, oldDate)
        XCTAssertEqual(preferences.portablePreferences.windowPosition, .screenCenter)
    }

    func testMainWindowBridgeReportsEachWindowOnlyWhenAttachmentChanges() {
        let firstWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let secondWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        var reportedWindows: [NSWindow] = []
        let bridge = MainWindowRegistrationView { reportedWindows.append($0) }

        firstWindow.contentView?.addSubview(bridge)
        bridge.viewDidMoveToWindow()
        XCTAssertEqual(reportedWindows.count, 1)
        XCTAssertTrue(reportedWindows.first === firstWindow)

        bridge.removeFromSuperview()
        firstWindow.contentView?.addSubview(bridge)
        XCTAssertEqual(reportedWindows.count, 1)

        bridge.removeFromSuperview()
        secondWindow.contentView?.addSubview(bridge)
        XCTAssertEqual(reportedWindows.count, 2)
        XCTAssertTrue(reportedWindows.last === secondWindow)
    }

    func testSuccessfulExternalOpenUsesNativeMiniaturization() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults))
        let window = MiniaturizationWindow()
        controller.registerMainWindow(window)

        controller.minimizeAfterSuccessfulOpen(.init(runningApplication: nil, bundleIdentifier: "com.apple.finder"))

        XCTAssertEqual(window.miniaturizeCount, 1)
        XCTAssertEqual(window.tabbingMode, .disallowed)
    }

    func testDisabledPreferenceAndSelfOpenLeaveWindowAlone() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = AppWindowPreferences(defaults: defaults)
        let controller = AppVisibilityController(preferences: preferences)
        let window = MiniaturizationWindow()
        controller.registerMainWindow(window)

        preferences.setHidesAfterOpen(false)
        controller.minimizeAfterSuccessfulOpen(.init(runningApplication: nil, bundleIdentifier: "com.apple.finder"))
        preferences.setHidesAfterOpen(true)
        controller.minimizeAfterSuccessfulOpen(.init(runningApplication: .current, bundleIdentifier: Bundle.main.bundleIdentifier))

        XCTAssertEqual(window.miniaturizeCount, 0)
    }

    func testInstancePriorityUsesLaunchDateThenProcessIdentifier() {
        let earlier = Date(timeIntervalSince1970: 100)
        let later = Date(timeIntervalSince1970: 200)
        XCTAssertTrue(AppInstancePolicy.precedes(launchDate: earlier, processIdentifier: 200,
                                               currentLaunchDate: later, currentProcessIdentifier: 100))
        XCTAssertFalse(AppInstancePolicy.precedes(launchDate: later, processIdentifier: 100,
                                                currentLaunchDate: earlier, currentProcessIdentifier: 200))
        XCTAssertTrue(AppInstancePolicy.precedes(launchDate: earlier, processIdentifier: 100,
                                               currentLaunchDate: earlier, currentProcessIdentifier: 200))
        XCTAssertFalse(AppInstancePolicy.precedes(launchDate: nil, processIdentifier: 200,
                                                currentLaunchDate: nil, currentProcessIdentifier: 100))
        XCTAssertFalse(AppInstancePolicy.precedes(launchDate: earlier, processIdentifier: 100,
                                                currentLaunchDate: earlier, currentProcessIdentifier: 100))
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "inchspace-tests-window-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }
}

@MainActor
private final class MiniaturizationWindow: NSWindow {
    private(set) var miniaturizeCount = 0

    override var isVisible: Bool { true }
    override var isMiniaturized: Bool { miniaturizeCount > 0 }

    override func miniaturize(_ sender: Any?) {
        miniaturizeCount += 1
    }
}
