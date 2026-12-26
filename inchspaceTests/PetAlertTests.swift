import AppKit
import XCTest
@testable import inchspace

@MainActor
final class PetAlertTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let name = "PetAlertTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testDetailsRequireExplicitAuthorizationAndLegacyPreferencesStayHidden() throws {
        let store = try defaults()
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(PetPreferences())) as? [String: Any])
        legacy.removeValue(forKey: "storedShowsDetails")
        legacy["privateMode"] = false
        store.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "desktopPet.preferences.v1")
        XCTAssertFalse(PetPreferences.load(from: store).showsDetails)

        let sink = PetAlertSink(defaults: store, factory: { _, _ in nil })
        sink.setEnabled(.servers, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        let alert = PetAlert(kind: .servers, title: "生产数据库", detail: "prod-db.internal", mood: .offline)
        XCTAssertFalse(sink.revealsDetails)
        XCTAssertEqual(sink.displayedTitle(for: alert), "服务器断连")
        XCTAssertEqual(sink.displayedDetail(for: alert), "连接状态异常，请打开寸空间查看。")

        var saved = PetPreferences.load(from: store)
        saved.showsDetails = true
        saved.save(to: store)
        XCTAssertTrue(PetPreferences.load(from: store).showsDetails)
        sink.options.showsDetails = true
        XCTAssertTrue(sink.revealsDetails)
        XCTAssertEqual(sink.displayedTitle(for: alert), "生产数据库")
        XCTAssertEqual(sink.displayedDetail(for: alert), "prod-db.internal")

        sink.options.privateMode = true
        XCTAssertFalse(sink.revealsDetails)
        sink.options.privateMode = false
        sink.mute(until: Date().addingTimeInterval(60))
        XCTAssertTrue(sink.quiet)
        XCTAssertFalse(sink.revealsDetails)
        sink.mute(until: nil)
        XCTAssertTrue(sink.revealsDetails)

        sink.setEnabled(.focus, true)
        sink.options.importantOnly = true
        sink.companion.begin(.focus, minutes: 25)
        XCTAssertTrue(sink.focused)
        XCTAssertFalse(sink.revealsDetails)
        sink.companion.end(.focus)
        XCTAssertTrue(sink.revealsDetails)
    }

    func testDestructiveActionRequiresExplicitConfirmationAndRevalidates() async throws {
        let sink = PetAlertSink(defaults: try defaults(), factory: { _, _ in nil })
        sink.setEnabled(.runner, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }

        var performed = 0
        var valid = true
        let alert = PetAlert(
            kind: .runner,
            title: "任务已启动",
            detail: "开发服务器",
            actions: [PetAlertAction("停止", destructive: true) { performed += 1 }],
            isValid: { valid }
        )
        sink.post(alert)
        sink.respond(to: alert.id, action: 0)
        XCTAssertEqual(performed, 0)
        XCTAssertEqual(sink.notice?.id, alert.id)
        XCTAssertEqual(sink.confirmation?.subject, .alert(id: alert.id, actionIndex: 0))
        sink.respond(to: alert.id, action: 0)
        XCTAssertEqual(performed, 0)
        XCTAssertEqual(sink.confirmation?.subject, .alert(id: alert.id, actionIndex: 0))

        sink.cancelDestructiveConfirmation(for: .alert(id: alert.id, actionIndex: 0))
        XCTAssertNil(sink.confirmation)
        sink.respond(to: alert.id, action: 0)
        sink.setPaused(true)
        XCTAssertNil(sink.confirmation)
        sink.setPaused(false)
        XCTAssertEqual(performed, 0)
        XCTAssertEqual(sink.notice?.id, alert.id)

        sink.respond(to: alert.id, action: 0)
        valid = false
        sink.pruneInvalid()
        XCTAssertNil(sink.confirmation)
        XCTAssertNil(sink.notice)
        XCTAssertEqual(performed, 0)

        valid = true
        let successful = PetAlert(
            kind: .runner,
            title: "任务已启动",
            actions: [PetAlertAction("停止", destructive: true) { performed += 1 }],
            isValid: { valid }
        )
        sink.post(successful)
        sink.respond(to: successful.id, action: 0)
        XCTAssertEqual(performed, 0)
        sink.respond(to: successful.id, action: 0)
        XCTAssertEqual(performed, 0)
        XCTAssertNotNil(sink.confirmation)
        sink.confirmDestructiveAction(to: successful.id, action: 0)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(performed, 1)
        XCTAssertNil(sink.notice)
        XCTAssertNil(sink.confirmation)

        sink.seconds = 1
        let expiring = PetAlert(
            kind: .runner,
            title: "即将超时",
            actions: [PetAlertAction("停止", destructive: true) { performed += 1 }]
        )
        sink.post(expiring)
        sink.respond(to: expiring.id, action: 0)
        XCTAssertNotNil(sink.confirmation)
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertNil(sink.notice)
        XCTAssertNil(sink.confirmation)
        XCTAssertEqual(performed, 1)
    }

    func testBubbleDestructiveActionsRequireDetailsAuthorization() {
        XCTAssertFalse(PetDestructivePolicy.allowsBubbleAction(detailsVisible: false))
        XCTAssertTrue(PetDestructivePolicy.allowsBubbleAction(detailsVisible: true))
    }

    func testMissedPersistenceStoresOnlySafeNonActionableSummaries() async throws {
        let store = try defaults()
        let sink = PetAlertSink(defaults: store, factory: { _, _ in nil })
        sink.options.keepMissed = true
        sink.setEnabled(.servers, true)
        sink.setPetVisible(true)
        var performed = 0
        let image = NSImage(size: NSSize(width: 20, height: 20))
        let alert = PetAlert(
            kind: .servers,
            title: "生产数据库",
            detail: "prod-db.internal",
            thumbnail: image,
            mood: .offline,
            actions: [PetAlertAction("停止服务", destructive: true) { performed += 1 }]
        )
        sink.remember(alert: alert)

        let raw = try XCTUnwrap(store.data(forKey: PetAlertSink.missedStorageKey))
        let text = String(decoding: raw, as: UTF8.self)
        XCTAssertFalse(text.contains("生产数据库"))
        XCTAssertFalse(text.contains("prod-db.internal"))
        XCTAssertFalse(text.contains("停止服务"))
        let stored = try JSONDecoder().decode([PetMissedSummary].self, from: raw)
        XCTAssertEqual(stored, [PetMissedSummary(kind: .servers, date: stored[0].date, title: "服务器断连",
                                                 detail: "连接状态异常，请打开寸空间查看。")])

        let restored = PetAlertSink(defaults: store, factory: { _, _ in nil })
        XCTAssertEqual(restored.enabled, [.servers])
        let item = try XCTUnwrap(restored.missed.first)
        XCTAssertEqual(item.alert?.title, "服务器断连")
        XCTAssertEqual(item.alert?.detail, "连接状态异常，请打开寸空间查看。")
        XCTAssertTrue(item.alert?.actions.isEmpty == true)
        XCTAssertNil(item.alert?.thumbnail)
        XCTAssertNil(item.alert?.onDisplay)
        XCTAssertTrue(item.alert?.files.isEmpty == true)

        let freshCopy = PetAlertSink(defaults: store, factory: { _, _ in nil })
        XCTAssertEqual(freshCopy.missed.count, 1)
        restored.setPetVisible(true)
        defer { restored.setPetVisible(false) }
        let mail = PetMailAlerts(defaults: store)
        await restored.replay(item.id, mail: mail)
        XCTAssertEqual(restored.notice?.actions.count, 0)
        XCTAssertEqual(restored.notice?.title, "服务器断连")
        XCTAssertTrue(restored.missed.isEmpty)
        XCTAssertEqual(performed, 0)

        sink.setPetVisible(false)
        XCTAssertNil(store.data(forKey: PetAlertSink.missedStorageKey))
        XCTAssertTrue(PetAlertSink(defaults: store, factory: { _, _ in nil }).missed.isEmpty)
    }

    func testSettingsIncludeEverySourceOnceAndUseAvailableSymbols() {
        let kinds = PetAlertGroup.frequent + PetAlertGroup.allCases.flatMap(\.kinds)
        XCTAssertEqual(kinds.count, Set(kinds).count)
        XCTAssertEqual(Set(kinds), Set(PetAlertKind.allCases))
        for kind in kinds {
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertNotNil(NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil), kind.symbol)
        }
    }

    func testSettingsSearchFindsEveryDisplayedTitleAndNestedOption() {
        XCTAssertTrue(PetSettingsSection.matches("桌宠 定时 免打扰").contains(.general))
        XCTAssertTrue(PetSettingsSection.matches("宠物 扬声器").contains(.audio))
        XCTAssertTrue(PetSettingsSection.matches("Nyako").contains(.appearance))
        XCTAssertEqual(PetCharacter.matching("机器人"), PetCharacter.characters(in: .robot))
        XCTAssertEqual(PetCharacter.matching("桌面宠物 二次元 nyako"), [.nyako])
        XCTAssertTrue(PetAlertSettings.search("桌宠 剪贴板 排除应用").kinds.contains(.clipboard))
        XCTAssertTrue(PetAlertSettings.search("GitHub 仓库").kinds.contains(.githubActions))
        XCTAssertTrue(PetAlertSettings.search("邮件 自动化").mail)
        XCTAssertEqual(PetSettingsQuery("桌宠 剪贴板 排除应用").matchingLabel(in: PetAlertKind.clipboard.settingsLabels), "排除应用…")
        XCTAssertTrue(PetSettingsSection.matches("免打扰").contains(.general))
        for label in ["按账户合并同时到达的邮件", "允许气泡显示具体详情", "静音时长", "到明天早上 8 点", "清空错过的提醒"] {
            XCTAssertTrue(PetSettingsSection.matches(label).contains(.general), label)
        }
        for (label, kind) in ["跟随前台窗口边缘": PetAlertKind.dock, "排除应用": .clipboard, "选择城市": .weatherSun, "选择项目": .git,
                              "owner/repo": .githubActions, "导入图片或图集": .customPet, "专注时只显示重要提醒": .focus] {
            XCTAssertTrue(PetAlertSettings.search(label).kinds.contains(kind), label)
        }
        XCTAssertTrue(PetSettingsSection.matches("双击").contains(.shortcuts))
        XCTAssertTrue(PetSettingsSection.matches("选择宠物").contains(.appearance))
        XCTAssertTrue(Set(PetAlertGroup.system.kinds).isSubset(of: PetAlertSettings.search("系统状态").kinds))
        XCTAssertEqual(PetAlertSettings.search("").kinds, PetAlertGroup.frequent)
        for name in ["", "新邮件提醒", "邮件", "邮箱", "apple mail", "iCloud", "outlook"] {
            XCTAssertTrue(PetAlertSettings.search(name).mail, name)
        }
        XCTAssertFalse(PetAlertSettings.search("截图").mail)
        for kind in PetAlertKind.allCases {
            XCTAssertTrue(PetAlertSettings.search(kind.title).kinds.contains(kind), kind.title)
        }
        for action in PetDropAction.allCases {
            XCTAssertTrue(PetAlertSettings.search(action.rawValue).kinds.contains(.drop), action.rawValue)
        }
        for type in PetClipboardType.allCases {
            XCTAssertTrue(PetAlertSettings.search(type.rawValue).kinds.contains(.clipboard), type.rawValue)
        }
    }

    func testEveryFeatureSwitchPersistsIndependentlyIncludingMail() throws {
        let store = try defaults()
        let sink = PetAlertSink(defaults: store)
        let mail = PetMailAlerts(defaults: store)
        XCTAssertFalse(mail.isEnabled)
        XCTAssertTrue(sink.enabled.isEmpty)
        mail.setEnabled(true)
        for kind in PetAlertKind.allCases {
            sink.setEnabled(kind, true)
            XCTAssertEqual(PetAlertSink(defaults: store).enabled, [kind])
            XCTAssertTrue(PetMailAlerts(defaults: store).isEnabled)
            sink.setEnabled(kind, false)
            XCTAssertTrue(PetAlertSink(defaults: store).enabled.isEmpty)
        }
        sink.setEnabled(.downloads, true)
        mail.setEnabled(false)
        XCTAssertEqual(PetAlertSink(defaults: store).enabled, [.downloads])
        XCTAssertFalse(PetMailAlerts(defaults: store).isEnabled)
    }

    func testBlockedNavigationOffersExplicitRetryAndDoesNotRunAfterDisable() async throws {
        var attempts = 0
        let sink = PetAlertSink(defaults: try defaults(), showWorkspace: { attempts += 1 }, factory: { _, _ in nil })
        sink.setEnabled(.runner, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        var performed = 0
        let alert = PetAlert(kind: .runner, title: "Done", actions: [PetAlertAction("查看日志") { [weak sink] in
            sink?.open(.runner) { performed += 1 }
        }])
        sink.post(alert)
        sink.respond(to: alert.id, action: 0)
        for _ in 0..<30 where attempts == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(attempts, 1)
        XCTAssertNil(sink.takeRequest(blocked: true))
        let retry = try XCTUnwrap(sink.notice)
        XCTAssertEqual(retry.actions.map(\.title), ["查看日志"])
        XCTAssertNil(sink.takeRequest())
        XCTAssertEqual(performed, 0)
        sink.respond(to: retry.id, action: 0)
        for _ in 0..<30 where attempts == 1 { try await Task.sleep(for: .milliseconds(10)) }
        guard case .tool(.runner, let perform) = sink.takeRequest() else { return XCTFail("Missing retry") }
        perform()
        XCTAssertEqual(performed, 1)
        sink.post(alert)
        sink.respond(to: alert.id, action: 0)
        for _ in 0..<30 where attempts == 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(attempts, 3)
        sink.setEnabled(.runner, false)
        XCTAssertNil(sink.takeRequest())
        XCTAssertEqual(performed, 1)
    }

    func testOptInAndPetVisibilityGateEachMonitorAndRestoreOnlyPreferences() throws {
        let store = try defaults()
        var monitors: [PetAlertKind: TestPetSource] = [:]
        let sink = PetAlertSink(defaults: store, factory: { kind, _ in
            let monitor = monitors[kind] ?? TestPetSource()
            monitors[kind] = monitor
            return monitor
        })
        XCTAssertTrue(sink.enabled.isEmpty)
        sink.setEnabled(.downloads, true)
        sink.setEnabled(.screenshots, true)
        sink.setEnabled(.clipboard, true)
        sink.seconds = 11
        sink.breakMinutes = 25
        sink.excludedApps = ["org.example.Excluded"]
        XCTAssertTrue(monitors.isEmpty)
        sink.setPetVisible(true)
        sink.setPetVisible(true)
        sink.setEnabled(.clipboard, true)
        XCTAssertEqual(monitors.mapValues(\.starts), [.downloads: 1, .screenshots: 1, .clipboard: 1])
        sink.post(PetAlert(kind: .clipboard, title: "Private"))
        sink.post(PetAlert(kind: .downloads, title: "File"))
        sink.setEnabled(.clipboard, false)
        XCTAssertEqual(sink.notice?.title, "File")
        XCTAssertEqual(monitors[.clipboard]?.stops, 1)
        XCTAssertEqual(monitors[.downloads]?.stops, 0)
        sink.setPetVisible(false)
        XCTAssertTrue(monitors.values.allSatisfy { $0.stops == 1 })
        XCTAssertNil(sink.notice)
        let next = PetAlertSink(defaults: store)
        XCTAssertEqual(next.enabled, [.downloads, .screenshots])
        XCTAssertEqual(next.seconds, 11)
        XCTAssertEqual(next.breakMinutes, 25)
        XCTAssertEqual(next.excludedApps, ["org.example.Excluded"])
        XCTAssertNil(next.notice)
        XCTAssertFalse(next.isEnabled(.downloads))
    }

    func testRevalidateAndRunOnlyOneActionOnTheVisibleEvent() async throws {
        let sink = PetAlertSink(defaults: try defaults(), factory: { _, _ in nil })
        sink.setEnabled(.downloads, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        let state = TestPetSource()
        let first = PetAlert(kind: .downloads, title: "1", actions: [PetAlertAction("打开") { state.start() }])
        let stale = PetAlert(kind: .downloads, title: "2", isValid: { state.valid })
        let last = PetAlert(kind: .downloads, title: "3", actions: [PetAlertAction("删除", destructive: true) { state.stop() }])
        sink.post(first)
        sink.post(stale)
        sink.post(last)
        sink.setPaused(true)
        sink.respond(to: first.id, action: 0)
        XCTAssertEqual(sink.notice?.id, first.id)
        sink.setPaused(false)
        state.valid = false
        sink.respond(to: first.id, action: 0)
        sink.respond(to: first.id, action: 0)
        XCTAssertEqual(sink.notice?.id, last.id)
        sink.respond(to: last.id)
        XCTAssertNil(sink.notice)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(state.starts, 1)
        XCTAssertEqual(state.stops, 0)
    }

    func testFailuresStayInTheBubbleAndDisableClearsIt() async throws {
        let sink = PetAlertSink(defaults: try defaults())
        sink.setPetVisible(true)
        sink.setEnabled(.terminal, true)
        let item = PetAlert(kind: .terminal, title: "任务完成", actions: [PetAlertAction("查看") { throw PetFileError.changed }])
        sink.post(item)
        sink.respond(to: item.id, action: 0)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(sink.notice?.detail, PetFileError.changed.localizedDescription)
        sink.setEnabled(.terminal, false)
        XCTAssertNil(sink.notice)
        sink.setPetVisible(false)
    }

    func testClipboardOutputIsMarkedAndWebsiteAddRespectsOngoingEdits() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sink = PetAlertSink(defaults: try defaults())
        sink.copyObject("Example" as NSString, to: board)
        XCTAssertTrue(PetAlertSink.isOwnCopy(board))
        XCTAssertEqual(board.string(forType: .string), "Example")
        let icon = try XCTUnwrap(NSImage(systemSymbolName: "star", accessibilityDescription: nil))
        sink.copyObject(icon, to: board)
        XCTAssertTrue(PetAlertSink.isOwnCopy(board))
        XCTAssertNotNil(NSImage(pasteboard: board))
        board.clearContents()
        board.setString("Example", forType: .string)
        XCTAssertFalse(PetAlertSink.isOwnCopy(board))

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let repo = LaunchpadRepository(persistence: LaunchpadPersistenceService(fileURL: folder.appending(path: "sites.json")))
        sink.repository = repo
        let url = try XCTUnwrap(URL(string: "https://example.org/pet"))
        repo.beginInteractiveMutation()
        XCTAssertThrowsError(try sink.addWebsite(url))
        repo.cancelInteractiveMutation()
        try sink.addWebsite(url)
        XCTAssertThrowsError(try sink.addWebsite(url))
        XCTAssertEqual(repo.library.items.filter { $0.target == .website(url: url.absoluteString) }.count, 1)
        repo.saveImmediately()
    }

    func testPausedInvalidEventYieldsToTheNextAndLateErrorsDoNotReplaceCurrentCopy() async throws {
        let sink = PetAlertSink(defaults: try defaults(), factory: { _, _ in nil })
        sink.setEnabled(.clipboard, true)
        sink.setEnabled(.terminal, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        let source = TestPetSource()
        let next = PetAlert(kind: .terminal, title: "命令结束")
        sink.post(PetAlert(kind: .clipboard, title: "过期", isValid: { source.valid }))
        sink.post(next)
        sink.setPaused(true)
        source.valid = false
        XCTAssertTrue(sink.setPaused(false))
        XCTAssertEqual(sink.notice?.id, next.id)
        sink.respond(to: next.id)
        source.valid = true
        let copy = PetAlert(kind: .clipboard, title: "图片", actions: [PetAlertAction("提取") {
            source.start()
            try await Task.sleep(for: .milliseconds(80))
            throw PetClipboardError.noText
        }], isValid: { source.valid })
        sink.post(copy)
        sink.respond(to: copy.id, action: 0)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(source.starts, 1)
        source.valid = false
        sink.post(PetAlert(kind: .clipboard, title: "颜色"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sink.notice?.title, "颜色")
    }

    func testQuietHoursContainStartExcludeEndAndNeverReplay() throws {
        var schedule = PetQuietHours(enabled: true, fullScreen: true)
        XCTAssertTrue(schedule.contains(minute: 23 * 60, isFullScreen: false))
        XCTAssertTrue(schedule.contains(minute: 479, isFullScreen: false))
        XCTAssertFalse(schedule.contains(minute: 480, isFullScreen: false))
        XCTAssertTrue(schedule.contains(minute: 720, isFullScreen: true))
        schedule.start = 6 * 60
        XCTAssertTrue(schedule.contains(minute: 400, isFullScreen: false))
        XCTAssertFalse(schedule.contains(minute: 490, isFullScreen: false))
        let store = try defaults()
        let sink = PetAlertSink(defaults: store)
        sink.setEnabled(.wechat, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        XCTAssertFalse(PetMessageApp.messages.deliver("hello", to: sink))
        XCTAssertTrue(PetMessageApp.wechat.deliver(String(repeating: "x", count: 200), to: sink))
        XCTAssertEqual(sink.notice?.detail.count, 90)
        XCTAssertEqual(sink.notice?.actions.map(\.title), ["打开应用"])
        sink.schedule = PetQuietHours(enabled: true, start: 180, end: 180)
        XCTAssertTrue(sink.quiet)
        XCTAssertNil(sink.notice)
        XCTAssertFalse(PetMessageApp.wechat.deliver("hello", to: sink))
        XCTAssertEqual(PetAlertSink(defaults: store).schedule, sink.schedule)
        sink.schedule.enabled = false
        XCTAssertNil(sink.notice)
    }

    func testTimerWaitsForHoverOrHigherPriorityNotice() async throws {
        let sink = PetAlertSink(defaults: try defaults())
        sink.seconds = 1
        sink.setEnabled(.qq, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        XCTAssertTrue(PetMessageApp.qq.deliver(nil, to: sink))
        let id = try XCTUnwrap(sink.notice?.id)
        sink.hover(true, id: id)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(sink.notice?.id, id)
        sink.setPaused(true)
        sink.hover(false, id: id)
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(sink.notice?.id, id)
        sink.setPaused(false)
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertNil(sink.notice)
    }

    func testBubbleOpensWithoutActivationAndAcceptsThePrimaryButton() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No window server")
        let store = try defaults()
        let sink = PetAlertSink(defaults: store, factory: { _, _ in nil })
        sink.setEnabled(.screenshots, true)
        sink.setPetVisible(true)
        let panel = DesktopPetPanel(defaults: store, onTap: {}, onHide: {}, onSettings: {})
        panel.update(content: PetPortrait(character: .jiajia), size: PetSize.medium.dimensions, toolTip: "宠物")
        let bubble = PetMailBubble(pet: panel)
        defer { bubble.dismiss(); panel.close(); sink.setPetVisible(false) }
        let event = TestPetSource()
        let alert = PetAlert(kind: .screenshots, title: "截图已保存", detail: "示例截图.png", actions: [
            PetAlertAction("复制") { event.start() }, PetAlertAction("翻译") {}, PetAlertAction("预览") {},
            PetAlertAction("移到废纸篓", destructive: true) { event.stop() }
        ])
        sink.post(alert)
        panel.orderFrontRegardless()
        bubble.show(alert, sink: sink)
        bubble.contentView?.layoutSubtreeIfNeeded()
        bubble.displayIfNeeded()
        XCTAssertTrue(bubble.parent === panel)
        XCTAssertEqual(bubble.frame.width, 332)
        XCTAssertFalse(bubble.canBecomeKey)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 111, y: 38), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bubble.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            bubble.sendEvent(click)
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(sink.notice)
        XCTAssertEqual(event.starts, 1)
        XCTAssertEqual(event.stops, 0)
    }
}

@MainActor
private final class TestPetSource: PetAlertMonitor {
    var starts = 0
    var stops = 0
    var valid = true
    func start() { starts += 1 }
    func stop() { stops += 1 }
}
