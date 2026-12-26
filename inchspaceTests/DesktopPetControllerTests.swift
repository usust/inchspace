import AppKit
import XCTest
@testable import inchspace

@MainActor
final class DesktopPetControllerTests: XCTestCase {
    private let output = PetAudioOutput(uid: "usb", name: "USB DAC", kind: .unknown)

    private func makeDefaults() throws -> UserDefaults {
        let suite = "DesktopPetControllerTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func testPreviewAndPanelShareOneListenerUntilBothClose() throws {
        let monitor = FakePetMonitor()
        let pet = DesktopPetController(defaults: try makeDefaults(), monitor: monitor)
        defer { pet.setEnabled(false) }
        pet.start()
        XCTAssertFalse(pet.isEnabled)
        XCTAssertEqual(pet.character, .maltese)
        XCTAssertEqual(pet.size, .medium)
        XCTAssertEqual(monitor.starts, 0)

        pet.setPageVisible(true)
        monitor.send(output)
        pet.setEnabled(true)
        pet.start()
        pet.setPageVisible(false)
        XCTAssertEqual(pet.output, output)
        pet.setPageVisible(true)
        pet.setEnabled(false)
        XCTAssertEqual(monitor.starts, 1)
        XCTAssertEqual(monitor.stops, 0)
        pet.setPageVisible(false)
        XCTAssertEqual(monitor.stops, 1)
        XCTAssertEqual(pet.output, .unavailable)
        pet.setPageVisible(true)
        XCTAssertEqual(monitor.starts, 2)
        pet.setPageVisible(false)
    }

    func testTerminationStopsMonitoringWithoutDisablingThePetOnNextLaunch() throws {
        let defaults = try makeDefaults()
        let monitor = FakePetMonitor()
        let pet = DesktopPetController(defaults: defaults, monitor: monitor)
        pet.setEnabled(true)
        pet.prepareForTermination()
        XCTAssertNil(pet.panel)
        XCTAssertEqual(monitor.stops, 1)
        XCTAssertTrue(DesktopPetController(defaults: defaults, monitor: monitor).isEnabled)
    }

    func testTerminationPreservesOnlySafeMissedSummaryUntilNextLaunch() throws {
        let defaults = try makeDefaults()
        let alerts = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        alerts.options.keepMissed = true
        alerts.setEnabled(.servers, true)
        alerts.setPetVisible(true)
        alerts.remember(alert: PetAlert(kind: .servers, title: "生产数据库", detail: "prod-db.internal",
                                        mood: .offline, actions: [PetAlertAction("停止服务", destructive: true) {}]))
        let pet = DesktopPetController(defaults: defaults, monitor: FakePetMonitor(), alerts: alerts)
        pet.prepareForTermination()

        let restored = PetAlertSink(defaults: defaults, factory: { _, _ in nil })
        XCTAssertEqual(restored.missed.count, 1)
        XCTAssertEqual(restored.missed.first?.alert?.title, "服务器断连")
        XCTAssertEqual(restored.missed.first?.alert?.detail, "连接状态异常，请打开寸空间查看。")
        XCTAssertTrue(restored.missed.first?.alert?.actions.isEmpty == true)

        restored.setPetVisible(true)
        restored.setPetVisible(false)
        XCTAssertTrue(PetAlertSink(defaults: defaults, factory: { _, _ in nil }).missed.isEmpty)
    }

    func testOverridesFollowDeviceIdentityAndIgnoreMissingOutput() throws {
        let monitor = FakePetMonitor()
        let pet = DesktopPetController(defaults: try makeDefaults(), monitor: monitor)
        pet.setPageVisible(true)
        defer { pet.setPageVisible(false) }
        monitor.send(output)
        pet.deviceOverride = .headphones
        XCTAssertEqual(pet.accessory, .headphones)
        XCTAssertEqual(pet.output, output)
        monitor.send(.init(uid: "other", name: output.name, kind: .speaker))
        XCTAssertNil(pet.deviceOverride)
        XCTAssertEqual(pet.accessory, .speaker)
        monitor.send(.unavailable)
        pet.deviceOverride = .speaker
        XCTAssertNil(pet.deviceOverride)
        XCTAssertEqual(pet.accessory, .unknown)
        monitor.send(.init(uid: output.uid, name: "Renamed", kind: .speaker))
        XCTAssertEqual(pet.accessory, .headphones)
        pet.deviceOverride = nil
        XCTAssertEqual(pet.accessory, .speaker)
    }

    func testTurningOffAudioDecorationStopsListeningAndRetainsDevicePreference() throws {
        let monitor = FakePetMonitor()
        let defaults = try makeDefaults()
        let pet = DesktopPetController(defaults: defaults, monitor: monitor)
        pet.setPageVisible(true)
        defer { pet.setPageVisible(false) }
        monitor.send(output)
        pet.deviceOverride = .headphones
        pet.showsAudio = false
        XCTAssertEqual(monitor.stops, 1)
        XCTAssertEqual(pet.output, .unavailable)
        XCTAssertEqual(pet.accessory, .unknown)
        XCTAssertFalse(DesktopPetController(defaults: defaults, monitor: monitor).showsAudio)
        pet.showsAudio = true
        monitor.send(output)
        XCTAssertEqual(monitor.starts, 2)
        XCTAssertEqual(pet.accessory, .headphones)
    }

    func testRelaunchRestoresPreferencesAndStartsOnlyOnce() throws {
        let defaults = try makeDefaults()
        let monitor = FakePetMonitor()
        let pet = DesktopPetController(defaults: defaults, monitor: monitor)
        pet.character = .polin
        pet.size = .large
        pet.setEnabled(true)
        monitor.send(output)
        pet.deviceOverride = .speaker
        let restored = DesktopPetController(defaults: defaults, monitor: monitor)
        pet.setEnabled(false)
        defer { restored.setEnabled(false) }
        XCTAssertTrue(restored.isEnabled)
        XCTAssertEqual(restored.character, .polin)
        XCTAssertEqual(restored.size, .large)
        restored.start()
        restored.start()
        XCTAssertEqual(monitor.starts, 2)
        monitor.send(output)
        XCTAssertEqual(restored.deviceOverride, .speaker)
        XCTAssertEqual(restored.accessory, .speaker)
    }

    func testChangingCharactersPreservesAudioPreferenceAndRestoresEverySelection() throws {
        let defaults = try makeDefaults()
        let monitor = FakePetMonitor()
        let pet = DesktopPetController(defaults: defaults, monitor: monitor)
        pet.setPageVisible(true)
        defer { pet.setPageVisible(false) }
        monitor.send(output)
        pet.deviceOverride = .headphones
        for character in PetCharacter.allCases {
            pet.character = character
            XCTAssertEqual(pet.accessory, .headphones)
            XCTAssertEqual(DesktopPetController(defaults: defaults, monitor: monitor).character, character)
        }
        XCTAssertEqual(monitor.starts, 1)
        XCTAssertEqual(monitor.stops, 0)
        defaults.set("missing", forKey: "desktopPet.character")
        XCTAssertEqual(DesktopPetController(defaults: defaults, monitor: monitor).character, .maltese)
    }

    func testPostureSubmenuAppliesAndRemembersTheSelectedPose() throws {
        let defaults = try makeDefaults()
        let pet = DesktopPetController(defaults: defaults, monitor: FakePetMonitor())
        XCTAssertTrue(pet.alerts.options.menu.contains(.posture))
        XCTAssertFalse(PetShortcut.gestures.contains(.posture))
        XCTAssertEqual(pet.alerts.style.posture, .automatic)
        func submenu() throws -> NSMenu {
            try XCTUnwrap(pet.makeMenu()?.item(withTitle: "切换姿势")?.submenu)
        }
        let initial = try submenu()
        XCTAssertEqual(initial.items.map(\.title), ["自动", "坐下", "趴下", "睡觉"])
        XCTAssertEqual(initial.items.map(\.state), [.on, .off, .off, .off])
        for posture: PetPosture in [.sit, .lie, .sleep, .automatic] {
            let menu = try submenu()
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == posture.title })
            menu.performActionForItem(at: index)
            XCTAssertEqual(pet.alerts.style.posture, posture)
            XCTAssertEqual(PetStyleStore(defaults: defaults).posture, posture)
            XCTAssertEqual(try submenu().items.filter { $0.state == .on }.map(\.title), [posture.title])
        }
    }

    func testRestingPanelStandsForRepeatedGreetingsAndResumesSelectedPosture() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No window server")
        let defaults = try makeDefaults()
        defaults.set(PetCharacter.robot.rawValue, forKey: "desktopPet.character")
        let pet = DesktopPetController(defaults: defaults, monitor: FakePetMonitor())
        pet.alerts.style.posture = .sleep
        pet.setEnabled(true)
        defer { pet.setEnabled(false) }
        let panel = try XCTUnwrap(pet.panel)
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.01
        func waitForRest(_ expected: Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while panel.isResting != expected && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(panel.isResting, expected, line: line)
        }
        try await waitForRest(true)
        // Allow the initial descent to finish, then interrupt a wake-up with a second tap.
        try await Task.sleep(for: .milliseconds(850))
        pet.run(.greet)
        try await Task.sleep(for: .milliseconds(60))
        pet.run(.greet)
        try await waitForRest(false)
        try await waitForRest(true)
        XCTAssertEqual(pet.alerts.style.posture, .sleep)
        pet.alerts.style.posture = .automatic
        try await waitForRest(false)
    }

    func testPostureMenuFollowsDisplayedBuiltInDailyAndCustomCharacter() throws {
        let pet = DesktopPetController(defaults: try makeDefaults(), monitor: FakePetMonitor())
        let alerts = pet.alerts
        alerts.options.menu = [.posture]
        for character in PetCharacter.allCases {
            pet.choose(character)
            XCTAssertNotNil(pet.makeMenu(), character.title)
        }
        alerts.style.favorites = [.lihua]
        alerts.setEnabled(.dailyPet, true)
        XCTAssertEqual(pet.activeBuiltIn, .lihua)
        XCTAssertNotNil(pet.makeMenu())

        alerts.setEnabled(.customPet, true)
        for (width, height) in [(960, 416), (960, 624), (768, 832)] {
            let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let custom = try PetCustomLibrary.normalize(XCTUnwrap(canvas.makeImage()), title: "自定义")
            alerts.style.select(custom.record.id, loaded: custom)
            XCTAssertNil(pet.activeBuiltIn)
            XCTAssertEqual(pet.makeMenu() != nil, height != 416)
        }
        alerts.setEnabled(.customPet, false)
        alerts.style.favorites = [.robot]
        XCTAssertEqual(pet.activeBuiltIn, .robot)
        XCTAssertNotNil(pet.makeMenu())
    }

    func testExistingMenuPreferencesDoNotGainPostureUntilSelected() throws {
        let defaults = try makeDefaults()
        var saved = PetPreferences()
        saved.menu = [.character, .settings]
        saved.tap = .terminal
        saved.doubleTap = .greet
        saved.save(to: defaults)
        let pet = DesktopPetController(defaults: defaults, monitor: FakePetMonitor())
        XCTAssertEqual(pet.alerts.options, saved)
        XCTAssertNil(pet.makeMenu()?.item(withTitle: "切换姿势"))
        pet.alerts.options.menu.insert(.posture)
        XCTAssertNotNil(pet.makeMenu()?.item(withTitle: "切换姿势"))
        XCTAssertTrue(PetPreferences.load(from: defaults).menu.contains(.posture))
        pet.alerts.options.menu.remove(.posture)
        XCTAssertEqual(PetPreferences.load(from: defaults), saved)
    }
}

@MainActor
private final class FakePetMonitor: PetOutputMonitoring {
    private(set) var starts = 0
    private(set) var stops = 0
    private var handler: (@MainActor (PetAudioOutput) -> Void)?

    func start(_ onChange: @escaping @MainActor (PetAudioOutput) -> Void) {
        starts += 1
        handler = onChange
    }

    func stop() {
        stops += 1
        handler = nil
    }

    func send(_ output: PetAudioOutput) { handler?(output) }
}
