import AppKit
import IOKit.ps
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class PetInteractionTests: XCTestCase {
    private func sink(_ kinds: PetAlertKind...) throws -> PetAlertSink {
        let name = "PetInteractionTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let sink = PetAlertSink(defaults: try XCTUnwrap(UserDefaults(suiteName: name)), factory: { _, _ in nil })
        for kind in kinds { sink.setEnabled(kind, true) }
        sink.setPetVisible(true)
        return sink
    }

    func testPriorityAndBatchProtectMeetingAndRetainHoveredFile() throws {
        let sink = try sink(.downloads, .calendar, .servers)
        defer { sink.setPetVisible(false) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try sink.setFolder(folder, for: .downloads)
        let current = PetAlert(kind: .downloads, title: "Current")
        let meeting = PetAlert(kind: .calendar, title: "Meeting")
        sink.post(current)
        sink.hover(true, id: current.id)
        sink.post(meeting)
        for row in 1...40 { sink.post(PetAlert(kind: .downloads, title: String(row))) }
        XCTAssertEqual(sink.notice?.id, current.id)
        sink.hover(false, id: current.id)
        XCTAssertEqual(sink.notice?.id, meeting.id)
        sink.respond(to: current.id)
        XCTAssertEqual(sink.notice?.id, meeting.id)
        sink.respond(to: meeting.id)
        XCTAssertEqual(sink.notice?.id, current.id)
        sink.respond(to: current.id)
        let batch = try XCTUnwrap(sink.notice)
        XCTAssertEqual(batch.fileCount, 40)
        XCTAssertFalse(batch.actions.contains(where: \.destructive))
        sink.respond(to: batch.id)
        XCTAssertNil(sink.notice)
    }

    func testPriorityProtectsUrgentQueueEvenWhenMergingOff() throws {
        let sink = try sink(.downloads, .calendar, .servers, .runner)
        defer { sink.setPetVisible(false) }
        sink.options.merge = false
        sink.post(PetAlert(kind: .calendar, title: "Meeting"))
        sink.post(PetAlert(kind: .servers, title: "Server"))
        sink.post(PetAlert(kind: .runner, title: "Runner", mood: .failure))
        for i in 1...30 { sink.post(PetAlert(kind: .downloads, title: "\(i)")) }
        var shown: [String] = []
        while let item = sink.notice, shown.count < 40 { shown.append(item.title); sink.respond(to: item.id) }
        XCTAssertEqual(shown.count, 17)
        XCTAssertEqual(shown.prefix(3), ["Meeting", "Server", "Runner"])
        sink.options.prioritize = false
        sink.post(PetAlert(kind: .downloads, title: "First"))
        sink.post(PetAlert(kind: .servers, title: "Second"))
        XCTAssertEqual(sink.notice?.title, "First")
    }

    func testExpiredQueuedAlertsMakeRoomBeforeDroppingAValidFailure() throws {
        let sink = try sink(.calendar, .servers, .runner)
        defer { sink.setPetVisible(false) }
        let meeting = PetAlert(kind: .calendar, title: "Meeting")
        sink.post(meeting)
        final class ServerState { var offline = true }
        let server = ServerState()
        for index in 0..<16 {
            sink.post(PetAlert(kind: .servers, title: "Server \(index)", isValid: { server.offline }))
        }
        server.offline = false
        let failure = PetAlert(kind: .runner, title: "Failed", mood: .failure)
        sink.post(failure)
        sink.respond(to: meeting.id)
        XCTAssertEqual(sink.notice?.id, failure.id)
    }

    func testInteractiveInterruptRetainsVisibleNoticeWhenQueueIsFull() throws {
        for prioritize in [false, true] {
            let sink = try sink(.runner, .drop)
            defer { sink.setPetVisible(false) }
            sink.options.prioritize = prioritize
            let current = PetAlert(kind: .runner, title: "Existing")
            sink.post(current)
            for i in 0..<16 { sink.post(PetAlert(kind: .runner, title: String(i))) }
            let manual = PetAlert(kind: .drop, title: "File")
            sink.post(manual)
            XCTAssertEqual(sink.notice?.id, manual.id)
            sink.respond(to: manual.id)
            XCTAssertEqual(sink.notice?.id, current.id)
            var count = 0
            while let next = sink.notice, count < 20 {
                count += 1
                sink.respond(to: next.id)
            }
            XCTAssertEqual(count, 16)
        }
    }

    func testPausedReplaySurvivesHoverMailAndAPriorityInterruptWithoutRestarting() async throws {
        let sink = try sink(.downloads, .calendar)
        defer { sink.setPetVisible(false) }
        sink.seconds = 1
        sink.options.keepMissed = true
        let item = PetAlert(kind: .downloads, title: "Missed")
        sink.remember(alert: item)
        let key = try XCTUnwrap(sink.missed.first?.id)
        await sink.replay(key, mail: PetMailAlerts(defaults: sink.defaults))
        try await Task.sleep(for: .milliseconds(550))
        sink.hover(true, id: item.id)
        try await Task.sleep(for: .milliseconds(300))
        sink.setPaused(true)
        try await Task.sleep(for: .milliseconds(300))
        sink.setPaused(false)
        XCTAssertEqual(sink.notice?.id, item.id)
        let important = PetAlert(kind: .calendar, title: "Meeting")
        sink.post(important)
        XCTAssertEqual(sink.notice?.id, important.id)
        sink.respond(to: important.id)
        XCTAssertTrue(sink.isReplaying)
        XCTAssertEqual(sink.notice?.id, item.id)
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertNil(sink.notice)
        XCTAssertTrue(sink.missed.isEmpty)
    }

    func testAllSuboptionsOffAndMenuOffLeaveNoHiddenActions() throws {
        let sink = try sink(.downloads, .clipboard, .drop)
        defer { sink.setPetVisible(false) }
        let pet = DesktopPetController(defaults: sink.defaults, alerts: sink)
        sink.options.keepMissed = true
        sink.remember(alert: PetAlert(kind: .downloads, title: "Missed"))
        sink.options.menu = []
        XCTAssertNil(pet.makeMenu())
        XCTAssertEqual(sink.missed.count, 1)
        sink.options.menu = [.settings]
        XCTAssertEqual(pet.makeMenu()?.items.first?.submenu?.items.count, 3)
        for type in PetClipboardType.allCases { sink.setAllowed(type, false) }
        for action in PetDropAction.allCases { sink.setAllowed(action, false) }
        XCTAssertEqual(sink.stateText(for: .clipboard), "待选择识别内容")
        XCTAssertEqual(sink.stateText(for: .drop), "待选择拖放操作")
        XCTAssertFalse(sink.acceptsDrops)
        sink.setAllowed(.organize, true)
        XCTAssertTrue(sink.acceptsDrops)
        XCTAssertEqual(sink.stateText(for: .clipboard), "待选择识别内容")
    }

    func testQuickActionCopiesRetainTheCommandButDecodingCannotRestoreIt() throws {
        let sink = try sink()
        defer { sink.setPetVisible(false) }
        sink.defaults.set(true, forKey: "desktopPet.enabled")
        sink.options.menu = [.privacy]
        let pet = DesktopPetController(defaults: sink.defaults, alerts: sink)
        let original = try XCTUnwrap(pet.makeMenu()?.items.first)
        let copy = try XCTUnwrap(original.copy() as? NSMenuItem)
        XCTAssertTrue(copy.target === copy)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(copy.action), to: copy.target, from: copy))
        XCTAssertTrue(sink.options.privateMode)

        let restored = type(of: original).init(coder: NSCoder())
        XCTAssertFalse(restored.isEnabled)
        XCTAssertNil(restored.action)
    }

    func testHistoryLimitPrivacyValidityDisablingAndExpiry() throws {
        let sink = try sink(.downloads, .clipboard, .manual, .code, .multiline, .qr, .drop)
        defer { sink.setPetVisible(false) }
        let now = Date()
        sink.remember(alert: PetAlert(kind: .downloads, title: "Off"))
        XCTAssertTrue(sink.missed.isEmpty)
        sink.options.keepMissed = true
        for kind in sink.enabled where kind != .downloads { sink.remember(alert: PetAlert(kind: kind, title: "Sensitive")) }
        XCTAssertTrue(sink.missed.isEmpty)
        for i in 1...12 { sink.remember(alert: PetAlert(kind: .downloads, title: "\(i)"), now: now) }
        XCTAssertEqual(sink.missed.count, 8)
        XCTAssertEqual(sink.missed.first?.alert?.title, "12")
        XCTAssertEqual(sink.missed.first?.title(privateMode: true), "已隐藏内容")
        sink.pruneInvalid(now: now.addingTimeInterval(600))
        XCTAssertTrue(sink.missed.isEmpty)
        let letter = PetMailMessage(id: 5, accountID: "sample", account: "sample", sender: "Mock", subject: "Subject")
        sink.remember(mail: .message(letter))
        sink.remember(mail: .message(letter))
        sink.remember(mail: .summary(.init(account: "sample", count: 3)))
        XCTAssertEqual(sink.missed.count, 1)
        sink.pruneMail(unread: [5])
        XCTAssertEqual(sink.missed.count, 1)
        sink.pruneMail(unread: [])
        XCTAssertTrue(sink.missed.isEmpty)
        sink.remember(alert: PetAlert(kind: .downloads, title: "File"))
        sink.setEnabled(.downloads, false)
        XCTAssertTrue(sink.missed.isEmpty)
        XCTAssertTrue(PetAlertSink(defaults: sink.defaults).missed.isEmpty)
    }

    func testOnlyTimeoutCanBeReplayedOnceAndMuteDropsStaleEvents() async throws {
        let sink = try sink(.downloads)
        defer { sink.setPetVisible(false) }
        sink.options.keepMissed = true
        sink.seconds = 1
        let mail = PetMailAlerts(defaults: sink.defaults)
        let first = PetAlert(kind: .downloads, title: "First")
        sink.post(first)
        sink.respond(to: first.id)
        XCTAssertTrue(sink.missed.isEmpty)
        sink.post(first)
        try await Task.sleep(for: .milliseconds(1250))
        let item = try XCTUnwrap(sink.missed.first)
        XCTAssertNil(sink.notice)
        await sink.replay(item.id, mail: mail)
        XCTAssertEqual(sink.notice?.id, first.id)
        XCTAssertTrue(sink.missed.isEmpty)
        try await Task.sleep(for: .milliseconds(1250))
        XCTAssertTrue(sink.missed.isEmpty)
        sink.remember(alert: first)
        sink.mute(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(sink.quiet)
        XCTAssertTrue(sink.missed.isEmpty)
        sink.post(first)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(sink.quiet)
        XCTAssertNil(sink.notice)
    }

    func testActivityIndeterminateProgressAndFeatureIsolation() throws {
        let sink = try sink(.aiActivity, .transferProgress)
        defer { sink.setPetVisible(false) }
        sink.setActivity(.aiActivity, id: "chat", title: "Thinking", mood: .thinking)
        sink.setActivity(.transferProgress, id: "files", title: "File", fraction: .nan, open: .remoteFiles)
        XCTAssertEqual(sink.activity?.description, "File")
        sink.setActivity(.transferProgress, id: "files", title: "File", fraction: 1.1, open: .remoteFiles)
        XCTAssertEqual(sink.activity?.description, "File · 100%")
        sink.setEnabled(.transferProgress, false)
        XCTAssertEqual(sink.activity?.mood, .thinking)
        sink.setActivity(.transferProgress, id: "files", title: "Late", fraction: 0.5)
        XCTAssertEqual(sink.activity?.title, "Thinking")
        sink.setActivity(.aiActivity, id: "chat", title: nil)
        XCTAssertNil(sink.activity)
    }

    func testClockTicksDoNotOverrideAnActiveTransferOrAI() throws {
        let sink = try sink(.countdown, .focus, .aiActivity, .transferProgress)
        defer { sink.setPetVisible(false) }
        let start = Date()
        sink.companion.begin(.countdown, minutes: 10, now: start)
        sink.companion.begin(.focus, minutes: 25, now: start)
        sink.setActivity(.aiActivity, id: "chat", title: "Thinking")
        sink.companion.tick(now: start.addingTimeInterval(5))
        XCTAssertEqual(sink.activity?.kind, .aiActivity)
        sink.setActivity(.transferProgress, id: "file", title: "Upload", fraction: 0.302)
        let first = sink.activity
        sink.setActivity(.transferProgress, id: "file", title: "Upload", fraction: 0.309)
        sink.companion.tick(now: start.addingTimeInterval(8))
        XCTAssertEqual(sink.activity, first)
        sink.setActivity(.transferProgress, id: "file", title: "Upload", fraction: 0.314)
        XCTAssertEqual(sink.activity?.description, "Upload · 31%")
        sink.setEnabled(.transferProgress, false)
        XCTAssertEqual(sink.activity?.kind, .aiActivity)
        sink.setEnabled(.aiActivity, false)
        XCTAssertEqual(sink.activity?.kind, .focus)
        sink.setEnabled(.focus, false)
        XCTAssertEqual(sink.activity?.kind, .countdown)
    }

    func testClocksAreIndependentAndUseWallTimeAcrossSleep() throws {
        let sink = try sink(.focus, .countdown, .downloads, .calendar)
        defer { sink.setPetVisible(false) }
        let start = Date()
        sink.options.importantOnly = true
        let clock = sink.companion
        clock.begin(.focus, minutes: 25, now: start)
        clock.begin(.countdown, minutes: 10, now: start)
        XCTAssertTrue(sink.focused)
        sink.post(PetAlert(kind: .downloads, title: "File"))
        XCTAssertNil(sink.notice)
        let meeting = PetAlert(kind: .calendar, title: "Meeting")
        sink.post(meeting)
        XCTAssertEqual(sink.notice?.id, meeting.id)
        sink.respond(to: meeting.id)
        clock.tick(now: start.addingTimeInterval(620), idle: 0)
        XCTAssertEqual(sink.notice?.kind, .countdown)
        XCTAssertTrue(clock.isFocusing)
        XCTAssertNil(clock.sessions[.countdown])
        sink.setEnabled(.countdown, false)
        clock.tick(now: start.addingTimeInterval(1501), idle: 0)
        XCTAssertFalse(sink.focused)
        XCTAssertEqual(sink.notice?.actions.map(\.title), ["休息 5 分钟", "继续专注"])
        clock.begin(.focus, minutes: 5, resting: true)
        XCTAssertFalse(sink.focused)
        XCTAssertNil(sink.notice)
        XCTAssertEqual(sink.activity?.mood, .breakTime)
        sink.setEnabled(.focus, false)
        XCTAssertTrue(clock.sessions.isEmpty)
        XCTAssertNil(sink.activity)
    }

    func testDailyGreetingAndWellnessSkipIdleIntervals() throws {
        let sink = try sink(.morning, .eyes)
        defer { sink.setPetVisible(false) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let eight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 19, hour: 8)))
        let clock = sink.companion
        sink.options.eyeMinutes = 5
        clock.tick(now: eight, idle: 301, calendar: calendar)
        XCTAssertNil(sink.notice)
        clock.tick(now: eight, idle: 0, calendar: calendar)
        let greeting = try XCTUnwrap(sink.notice)
        XCTAssertEqual(greeting.kind, .morning)
        sink.respond(to: greeting.id)
        for minute in 1...4 { clock.tick(now: eight.addingTimeInterval(Double(minute * 60)), idle: 1, calendar: calendar) }
        XCTAssertNil(sink.notice)
        clock.tick(now: eight.addingTimeInterval(300), idle: 301, calendar: calendar)
        for minute in 6...10 { clock.tick(now: eight.addingTimeInterval(Double(minute * 60)), idle: 1, calendar: calendar) }
        XCTAssertEqual(sink.notice?.kind, .eyes)
    }

    func testPresetsAndPreferencesDoNotEnableUnrelatedSources() throws {
        let sink = try sink(.clipboard, .screenshots)
        defer { sink.setPetVisible(false) }
        let mail = PetMailAlerts(defaults: sink.defaults)
        sink.options.doubleTap = .launchpad
        sink.options.menu = [.privacy, .settings]
        sink.options.privateMode = true
        PetPreset.developer.apply(to: sink, mail: mail)
        XCTAssertEqual(sink.enabled, PetPreset.developer.sources)
        XCTAssertTrue(sink.enabled.isDisjoint(with: [.clipboard, .githubActions, .docker, .git, .customPet]))
        XCTAssertFalse(mail.isEnabled)
        PetPreset.focus.apply(to: sink, mail: mail)
        XCTAssertTrue(sink.options.importantOnly)
        let stored = PetAlertSink(defaults: sink.defaults)
        XCTAssertEqual(stored.options, sink.options)
        XCTAssertEqual(stored.options.menu, [.privacy, .settings])
        XCTAssertEqual(stored.enabled, sink.enabled)
        XCTAssertFalse(stored.visible)
    }

    func testDeviceSignalsUseThresholdsAndHysteresis() throws {
        let a = PetLoadReading(user: 3, system: 5, idle: 10, nice: 0)
        let b = PetLoadReading(user: 90, system: 8, idle: 20, nice: 0)
        XCTAssertEqual(b.utilization(after: a), 0.90)
        XCTAssertNil(a.utilization(after: a))
        var load = PetLoadState()
        XCTAssertFalse(load.update(0.90))
        XCTAssertFalse(load.update(0.91))
        XCTAssertTrue(load.update(0.89))
        XCTAssertFalse(load.update(0.95))
        XCTAssertFalse(load.update(0.71))
        XCTAssertTrue(load.alerted)
        XCTAssertFalse(load.update(0.50))
        XCTAssertFalse(load.alerted)
        XCTAssertTrue(PetLoadState.volumeLow(free: 9, total: 100, previouslyLow: false))
        XCTAssertFalse(PetLoadState.volumeLow(free: 11, total: 100, previouslyLow: false))
        XCTAssertTrue(PetLoadState.volumeLow(free: 11, total: 100, previouslyLow: true))
        XCTAssertFalse(PetLoadState.volumeLow(free: 0, total: 0, previouslyLow: true))
        let accessory: [String: Any] = ["Product": "Test Buds", "BatteryPercentLeft": 44, "BatteryPercentRight": 18, "BatteryPercentCase": 4]
        XCTAssertEqual(PetAccessoryPower.percent(accessory, name: "Test Buds"), 18)
        XCTAssertNil(PetAccessoryPower.percent(accessory, name: "Mouse"))
        var state = PetSystemSignals()
        XCTAssertFalse(state.wifiRecovered(connected: true, uptime: 0))
        XCTAssertFalse(state.wifiRecovered(connected: false, uptime: 1))
        XCTAssertFalse(state.wifiRecovered(connected: true, uptime: 2))
        XCTAssertFalse(state.wifiRecovered(connected: false, uptime: 3))
        XCTAssertTrue(state.wifiRecovered(connected: true, uptime: 7))
        XCTAssertFalse(state.wifiRecovered(connected: true, uptime: 9))
        func battery(_ power: String) throws -> PetBatteryReading {
            try XCTUnwrap(PetBatteryReading([kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSCurrentCapacityKey: 75,
                                             kIOPSMaxCapacityKey: 100, kIOPSPowerSourceStateKey: power]))
        }
        XCTAssertFalse(state.unplugged(try battery(kIOPSBatteryPowerValue)))
        XCTAssertFalse(state.unplugged(try battery(kIOPSACPowerValue)))
        XCTAssertTrue(state.unplugged(try battery(kIOPSBatteryPowerValue)))
        XCTAssertFalse(state.unplugged(try battery(kIOPSBatteryPowerValue)))
    }

    func testEdgeSnapWithNegativeScreenOrigin() {
        let display = CGRect(x: -1600, y: -220, width: 1600, height: 970)
        let frame = CGRect(x: -1550, y: 130, width: 120, height: 115)
        XCTAssertEqual(DesktopPetPanel.snapped(frame, in: display), CGPoint(x: -1600, y: 130))
    }
}
