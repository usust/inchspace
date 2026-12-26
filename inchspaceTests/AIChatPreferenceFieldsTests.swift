import XCTest
@testable import inchspace

@MainActor
final class AIChatPreferenceFieldsTests: XCTestCase {
    private struct Fixture {
        let defaults: UserDefaults
        let persistence: LaunchpadPersistenceService
        let repository: LaunchpadRepository
        let terminal: TerminalManager
        let visibility: AppVisibilityController
        let fields: [AIConfigField]

        init(_ testCase: XCTestCase) throws {
            let suite = "AIChatPreferenceFieldsTests.\(UUID().uuidString)"
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            testCase.addTeardownBlock {
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            persistence = LaunchpadPersistenceService(fileURL: directory.appendingPathComponent("library.json"))
            repository = LaunchpadRepository(persistence: persistence)
            terminal = TerminalTestSupport.makeManager(preferences: TerminalPreferences(defaults: defaults), testCase: testCase)
            visibility = AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults))
            fields = AIChatPreferenceFields.make(repository: repository, terminal: terminal, visibility: visibility,
                                                 updates: nil, defaults: defaults)
        }

        func field(_ key: String) throws -> AIConfigField {
            try XCTUnwrap(fields.first { $0.key == key }, key)
        }

        func apply(_ key: String, _ value: AIConfigValue) async throws {
            let entry = try field(key)
            try entry.validate(value)
            try await entry.write(value, nil)
            XCTAssertEqual(try entry.read(nil), value, key)
        }
    }

    func testExampleAppliesWithoutSettingsWindowAndSurvivesReload() async throws {
        let f = try Fixture(self)
        f.repository.setLayout(rows: 2, columns: 8)
        let session = f.terminal.openLocalSession(directory: "/tmp")
        defer { f.terminal.close(session) }
        let values: [(String, AIConfigValue)] = [
            ("launchpad.rows", .int(4)), ("launchpad.columns", .int(6)),
            ("terminal.fontSize", .int(15)), ("pet.bubbleSeconds", .int(10))
        ]
        for (key, value) in values {
            let field = try f.field(key)
            XCTAssertNil(field.risk)
            XCTAssertFalse(field.privateValue)
            try await f.apply(key, value)
        }
        XCTAssertEqual(f.repository.library.layout.capacity, 24)
        XCTAssertEqual(LaunchpadRepository(persistence: f.persistence).library.layout, .init(rows: 4, columns: 6))
        XCTAssertEqual(session.terminalView.font.pointSize, 15)
        XCTAssertEqual(TerminalPreferences(defaults: f.defaults).fontSize, 15)
        XCTAssertEqual(DesktopPetController(defaults: f.defaults).alerts.seconds, 10)
        try await f.apply("pet.bubbleSeconds", try XCTUnwrap(f.field("pet.bubbleSeconds").reset))
        XCTAssertEqual(PetAlertSink(defaults: f.defaults).seconds, 8)
    }

    func testRegistryHasDistinctAddressableKeysAndValidDefaults() throws {
        let f = try Fixture(self)
        XCTAssertEqual(f.fields.count, 280)
        XCTAssertEqual(try f.field("shortcuts.toolMacLink").reset, .string("none"))
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("macLink.") })
        XCTAssertEqual(try f.field("shortcuts.toolNetworkHealth").reset, .string("none"))
        XCTAssertEqual(try f.field("petAlerts.networkHealth").reset, .bool(false))
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("networkHealth.") })
        XCTAssertEqual(try f.field("shortcuts.toolFileEncoding").reset, .string("none"))
        XCTAssertEqual(try f.field("shortcuts.toolTransferEstimate").reset, .string("none"))
        XCTAssertEqual(try f.field("shortcuts.toolWorkdays").reset, .string("none"))
        XCTAssertEqual(try f.field("shortcuts.toolDirectoryComparison").reset, .string("none"))
        XCTAssertEqual(try f.field("shortcuts.toolPdfPageSizes").reset, .string("none"))
        XCTAssertEqual(try f.field("shortcuts.toolQrCodeReader").reset, .string("none"))
        XCTAssertEqual(try f.field("shortcuts.toolImageMetadata").reset, .string("none"))
        XCTAssertEqual(f.fields.filter { $0.key.hasPrefix("shortcuts.tool") }.count, SidebarDestination.allCases.count)
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("directoryComparison.") })
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("pdfPageSizes.") })
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("fileEncoding.") || $0.key.hasPrefix("workdays.") })
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("transferEstimate.") })
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("qrCodeReader.") })
        XCTAssertFalse(f.fields.contains { $0.key.hasPrefix("imageMetadata.") })
        XCTAssertEqual(Set(f.fields.map(\.key)).count, f.fields.count)
        for field in f.fields {
            XCTAssertNotNil(field.key.wholeMatch(of: #/[a-zA-Z][a-zA-Z0-9.]{0,95}/#), field.key)
            let initial = try XCTUnwrap(field.reset, field.key)
            XCTAssertNoThrow(try field.validate(initial), field.key)
            XCTAssertEqual(try field.read(nil), initial, field.key)
        }
        XCTAssertFalse(f.fields.contains { $0.key == "updates.automatic" })
        XCTAssertEqual(f.fields.filter { $0.key.hasPrefix("petAlerts.") }.count, PetAlertKind.allCases.count + 1)
    }

    func testInvalidValuesFailBeforeMutation() throws {
        let f = try Fixture(self)
        let cases: [(String, AIConfigValue)] = [
            ("launchpad.rows", .int(9)), ("launchpad.columns", .int(2)), ("terminal.fontSize", .int(19)),
            ("terminal.fontSize", .number(15)), ("terminal.fontFamily", .string("unknown")),
            ("terminal.lineHeight", .number(1.11)), ("terminal.lineHeight", .number(.nan)),
            ("terminal.customCursorColor", .string("#FFFFFF and more")), ("terminal.customPrompt", .string("$(echo x)")),
            ("terminal.scrollbackLines", .int(6000)), ("pet.bubbleSeconds", .int(61)), ("pet.bubbleSeconds", .int(2)),
            ("pet.birthday", .string("02-30")), ("pet.quietStart", .string("24:00")), ("pet.waterMinutes", .int(7)),
            ("bitwarden.idleMinutes", .int(7)), ("pet.githubActionsTarget", .string("../invalid")),
            ("sidebar.pinnedTools", .string("terminal,terminal")), ("sidebar.pinnedTools", .string("overview")),
            ("overview.order", .string("summary,activity")), ("shortcuts.global", .string("cmd+q")),
            ("shortcuts.toolRunner", .string("shift+k")), ("shortcuts.capture", .string("cmd+cmd+t"))
        ]
        for (key, value) in cases {
            let field = try f.field(key)
            XCTAssertThrowsError(try field.validate(value), key)
            XCTAssertEqual(try field.read(nil), field.reset, key)
        }
        XCTAssertNil(try f.persistence.load())
    }

    func testLayoutSaveRejectsDragAndRestoresMemoryAfterDiskFailure() async throws {
        let f = try Fixture(self)
        let before = f.repository.library
        f.repository.beginInteractiveMutation()
        do { try await f.apply("launchpad.rows", .int(5)); XCTFail("拖动中不应保存布局") }
        catch AIChatToolError.executionFailed {}
        f.repository.cancelInteractiveMutation()
        XCTAssertEqual(f.repository.library, before)
        try FileManager.default.createDirectory(at: f.persistence.fileURL, withIntermediateDirectories: true)
        do { try await f.apply("launchpad.columns", .int(8)); XCTFail("写入目录不能报告成功") }
        catch AIChatToolError.executionFailed {}
        XCTAssertEqual(f.repository.library, before)
    }

    func testOverviewChangesPreserveHiddenStateAndShortcutsUseConflictChecks() async throws {
        let f = try Fixture(self)
        try await f.apply("overview.showActivity", .bool(false))
        let reversed = OverviewModule.allCases.reversed().map(\.rawValue).joined(separator: ",")
        try await f.apply("overview.order", .string(reversed))
        let state = OverviewModules(rawValue: try XCTUnwrap(f.defaults.string(forKey: OverviewModules.storageKey)))
        XCTAssertEqual(state.hidden, [.activity])
        XCTAssertEqual(state.order.first, .resources)
        try await f.apply("sidebar.pinnedTools", .string("runner,terminal"))
        XCTAssertEqual(PinnedTools(rawValue: try XCTUnwrap(f.defaults.string(forKey: PinnedTools.storageKey))).destinations,
                       [.runner, .terminal])
        try await f.apply("shortcuts.toolRunner", .string("ctrl+opt+r"))
        do { try await f.apply("shortcuts.toolTerminal", .string("ctrl+opt+r")); XCTFail("不能覆盖其他工具的快捷键") }
        catch AIChatToolError.unavailable {}
        let shortcuts = ToolShortcuts(defaults: f.defaults)
        XCTAssertEqual(shortcuts.keys[ToolTrigger.tool(.runner).id]?.keyLabel, "R")
        XCTAssertNil(shortcuts.keys[ToolTrigger.tool(.terminal).id])
        try await f.apply("shortcuts.toolRunner", .string("none"))
        XCTAssertTrue(ToolShortcuts(defaults: f.defaults).keys.isEmpty)
    }

    func testPetOptionsAndPreferencesUseLiveOwnersAndPrivateValuesAreRedacted() async throws {
        let f = try Fixture(self)
        try await f.apply("petAlerts.aiActivity", .bool(true))
        try await f.apply("petClipboard.image", .bool(false))
        try await f.apply("petDrop.compress", .bool(false))
        try await f.apply("pet.quietStart", .string("21:30"))
        try await f.apply("pet.birthday", .string("02-29"))
        try await f.apply("pet.size", .string("large"))
        try await f.apply("archive.browserLayout", .string("icons"))
        try await f.apply("window.position", .string("screenCenter"))
        let pet = DesktopPetController(defaults: f.defaults)
        XCTAssertEqual(pet.size, .large)
        XCTAssertTrue(pet.alerts.enabled.contains(.aiActivity))
        XCTAssertFalse(pet.alerts.visible)
        XCTAssertFalse(pet.alerts.allows(PetClipboardType.image))
        XCTAssertFalse(pet.alerts.allows(PetDropAction.compress))
        XCTAssertEqual(pet.alerts.schedule.start, 21 * 60 + 30)
        XCTAssertEqual(pet.alerts.style.birthday, .init(month: 2, day: 29))
        XCTAssertEqual(ArchiveViewModel(defaults: f.defaults).browserLayout, .icons)
        XCTAssertEqual(AppWindowPreferences(defaults: f.defaults).position, .screenCenter)
        for key in ["pet.nickname", "pet.birthday", "terminal.customDirectory", "terminal.customPrompt", "pet.githubActionsTarget"] {
            let field = try f.field(key)
            XCTAssertTrue(field.privateValue, key)
            XCTAssertFalse(field.display(.string("private-value")).contains("private-value"), key)
        }
        for key in ["bitwarden.idleMinutes", "petAlerts.mail", "petAlerts.clipboard", "petAlerts.git",
                    "petAlerts.weatherSun", "terminal.automaticallyReconnect", "terminal.confirmBeforeClosing"] {
            XCTAssertNotNil(try f.field(key).risk, key)
        }
    }

    func testPublicTextDoesNotEchoFreeformValuesFromExistingStorage() async throws {
        let f = try Fixture(self)
        f.terminal.preferences.customBackgroundColor = "private user data"
        let color = try f.field("terminal.customBackgroundColor")
        XCTAssertThrowsError(try color.read(nil))
        f.defaults.set("terminal,private user data", forKey: PinnedTools.storageKey)
        XCTAssertEqual(try f.field("sidebar.pinnedTools").read(nil), .string("terminal"))
        f.defaults.set("summary,private user data", forKey: OverviewModules.storageKey)
        XCTAssertEqual(try f.field("overview.order").read(nil), .string(OverviewModules().rawValue))
        try await f.apply("terminal.customBackgroundColor", .string("#FF01AF80"))
        try await f.apply("terminal.lineHeight", .number(1.35))
        XCTAssertEqual(TerminalPreferences(defaults: f.defaults).lineHeight, 1.35)
    }

    func testExternalEffectAndSecurityFieldsAlwaysRequireConfirmation() throws {
        let f = try Fixture(self)
        let keys = [
            "terminal.shell", "terminal.startupDirectory", "terminal.customDirectory", "terminal.cleanShellStartup",
            "terminal.automaticallyReconnect", "terminal.copySelectionAutomatically", "terminal.confirmBeforeClosing",
            "terminal.scrollbackLines", "bitwarden.lockOnSuspend", "bitwarden.idleMinutes", "pet.enabled",
            "pet.privateMode", "pet.keepMissed", "pet.dockToWindow", "petAlerts.mail", "petAlerts.calendar",
            "petAlerts.reminders", "petAlerts.clipboard", "petAlerts.qr", "petAlerts.multiline", "petAlerts.code",
            "petAlerts.downloads", "petAlerts.screenshots", "petAlerts.duplicates", "petAlerts.screenshotClutter",
            "petAlerts.desktopClutter", "petAlerts.downloadBacklog", "petAlerts.largeDownloads", "petAlerts.codex",
            "petAlerts.autoArchive", "petAlerts.git", "petAlerts.docker", "petAlerts.githubActions",
            "petAlerts.weatherRain", "petAlerts.weatherSun", "petAlerts.dock", "petAlerts.focus", "petAlerts.countdown",
            "pet.dockerTarget", "pet.githubActionsTarget"
        ] + PetClipboardType.allCases.map { "petClipboard.\($0)" }
        for key in keys {
            let field = try f.field(key)
            XCTAssertFalse(try XCTUnwrap(field.risk, key).isEmpty, key)
        }
        for key in ["bitwarden.lockOnSuspend", "bitwarden.idleMinutes", "terminal.customDirectory",
                    "pet.dockerTarget", "pet.githubActionsTarget"] {
            XCTAssertTrue(try f.field(key).privateValue, key)
        }
        for key in ["terminal.fontSize", "terminal.fontFamily", "pet.bubbleSeconds", "pet.size",
                    "launchpad.rows", "launchpad.columns", "overview.showFavorites", "sidebar.chatHistoryVisible"] {
            XCTAssertNil(try f.field(key).risk, key)
        }
    }

    func testEveryPetAlertAndMonitorControlRequiresConfirmation() throws {
        let f = try Fixture(self)
        let permissions = AIChatPermissions(defaults: f.defaults)
        permissions.configure(manage: true, share: true, for: nil)
        let configuration = AIChatConfiguration(f.fields)
        let chat = AIChatSession(AIChatConversation())

        let alertKeys = PetAlertKind.allCases.map { "petAlerts.\($0.rawValue)" } + ["petAlerts.mail"]
        let monitorKeys = [PetAlertKind.screenshotClutter, .desktopClutter, .downloadBacklog, .largeDownloads]
            .map { "petLimits.\($0.rawValue)" }
            + PetClipboardType.allCases.map { "petClipboard.\($0)" }
            + ["pet.enabled", "pet.keepMissed", "pet.privateMode", "pet.dockToWindow",
               "pet.dockerTarget", "pet.githubActionsTarget"]

        for key in alertKeys {
            let field = try f.field(key)
            XCTAssertFalse(try XCTUnwrap(field.risk, key).isEmpty, key)
            let action = try AIChatToolAction(
                call: .init(id: key, name: AIChatTool.updateSettings.rawValue,
                            arguments: #"{"changes":[{"key":"\#(key)","value":true}]}"#),
                allowed: [.updateSettings]
            )
            let plan = try configuration.plan(action, question: "开启\(field.title)", chat: chat)
            XCTAssertTrue(plan.hasRisk, key)
            guard case .confirm = permissions.decision(for: action, question: "开启\(field.title)",
                                                       needsTarget: false, risk: plan.hasRisk) else {
                return XCTFail("自动管理仍必须确认 \(key)")
            }
        }
        for key in monitorKeys {
            XCTAssertFalse(try XCTUnwrap(try f.field(key).risk, key).isEmpty, key)
        }
        for key in monitorKeys where key.hasPrefix("petLimits.") {
            let field = try f.field(key)
            guard case .int(let initial) = try field.read(nil) else {
                XCTFail("阈值字段必须为整数：\(key)")
                continue
            }
            let updated = initial + 10
            let action = try AIChatToolAction(
                call: .init(id: key, name: AIChatTool.updateSettings.rawValue,
                            arguments: #"{"changes":[{"key":"\#(key)","value":\#(updated)}]}"#),
                allowed: [.updateSettings]
            )
            let plan = try configuration.plan(action, question: "把\(field.title)改成 \(updated)", chat: chat)
            XCTAssertTrue(plan.hasRisk, key)
        }
    }

    func testPetConfigurationDoesNotDisplayThePetOrStartDisabledMonitors() async throws {
        let f = try Fixture(self)
        let sink = PetAlertSink(defaults: f.defaults, factory: { _, _ in
            XCTFail("修改偏好不能自行启动监听")
            return nil
        })
        let pet = DesktopPetController(defaults: f.defaults, alerts: sink)
        let fields = AIChatPreferenceFields.petFields(pet)
        let examples: [(String, AIConfigValue)] = [
            ("pet.bubbleSeconds", .int(12)), ("petAlerts.aiActivity", .bool(true)),
            ("pet.githubActionsTarget", .string("example/repository")), ("pet.dockerTarget", .string("local-container")),
            ("petLimits.largeDownloads", .int(100)), ("petMenu.terminal", .bool(false)),
            ("petFavorites.maltese", .bool(true))
        ]
        for (key, value) in examples {
            let field = try XCTUnwrap(fields.first { $0.key == key })
            try field.validate(value)
            try await field.write(value, nil)
        }
        XCTAssertFalse(pet.isEnabled)
        XCTAssertNil(pet.panel)
        XCTAssertEqual(sink.enabled, [.aiActivity])
        XCTAssertEqual(sink.seconds, 12)
        XCTAssertFalse(sink.options.menu.contains(.terminal))
        XCTAssertEqual(sink.style.favorites, [.maltese])
        XCTAssertEqual(sink.limit(.largeDownloads), 100)
        XCTAssertEqual(PetDeveloperTarget.load(.githubActions, defaults: f.defaults), .actions("example/repository"))
        XCTAssertEqual(PetDeveloperTarget.load(.docker, defaults: f.defaults), .docker("local-container"))
    }

    func testAtLeastOneOverviewModuleRemainsVisible() async throws {
        let f = try Fixture(self)
        for item in OverviewModule.allCases.dropFirst() {
            try await f.apply("overview.show\(item.rawValue.capitalized)", .bool(false))
        }
        do { try await f.apply("overview.showSummary", .bool(false)); XCTFail("总览必须保留至少一个模块") }
        catch AIChatToolError.unavailable {}
        let state = OverviewModules(rawValue: try XCTUnwrap(f.defaults.string(forKey: OverviewModules.storageKey)))
        XCTAssertEqual(state.visible, [.summary])
    }

    func testBatchUndoPreservesLaterManualEditsAndStaysInTheConversation() async throws {
        let f = try Fixture(self)
        try f.repository.saveEdit { f.repository.setLayout(rows: 3, columns: 5) }
        let config = AIChatConfiguration(f.fields)
        let chat = AIChatSession(AIChatConversation())
        let changes = #"""
        {"changes":[{"key":"launchpad.rows","value":4},{"key":"launchpad.columns","value":6},
                    {"key":"terminal.fontSize","value":15},{"key":"pet.bubbleSeconds","value":10}]}
        """#
        let action = try AIChatToolAction(call: .init(id: "edit", name: "update_settings", arguments: changes),
                                          allowed: [.updateSettings])
        let plan = try config.plan(action, question: "把启动台改为 4 行 6 列，终端字号改成 15，桌宠气泡停留 10 秒", chat: chat)
        XCTAssertFalse(plan.needsSelection)
        XCTAssertFalse(plan.hasRisk)
        let result = try await config.apply(plan, action: action, chat: chat, recordID: UUID(), check: {})
        XCTAssertFalse(result.failed)
        XCTAssertEqual(f.repository.library.layout, .init(rows: 4, columns: 6))
        XCTAssertEqual(f.terminal.preferences.fontSize, 15)
        XCTAssertEqual(try f.field("pet.bubbleSeconds").read(nil), .int(10))

        f.terminal.preferences.fontSize = 16
        let undo = AIChatToolAction(tool: .undoSettings)
        XCTAssertThrowsError(try config.plan(undo, question: "撤销", chat: AIChatSession(AIChatConversation())))
        let undoPlan = try config.plan(undo, question: "撤销刚才的修改", chat: chat)
        let restored = try await config.apply(undoPlan, action: undo, chat: chat, recordID: UUID(), check: {})
        XCTAssertFalse(restored.failed)
        XCTAssertEqual(try f.persistence.load()?.layout, .init(rows: 3, columns: 5))
        XCTAssertEqual(f.terminal.preferences.fontSize, 16)
        XCTAssertEqual(try f.field("pet.bubbleSeconds").read(nil), .int(8))
        XCTAssertNil(chat.configUndo)
    }

    func testBatchRestoresEarlierPreferencesWhenLaunchpadCannotBeSaved() async throws {
        let f = try Fixture(self)
        let config = AIChatConfiguration(f.fields)
        let chat = AIChatSession(AIChatConversation())
        let json = #"{"changes":[{"key":"terminal.fontSize","value":16},{"key":"launchpad.rows","value":5}]}"#
        let action = try AIChatToolAction(call: .init(id: "batch", name: "update_settings", arguments: json),
                                          allowed: [.updateSettings])
        let plan = try config.plan(action, question: "终端字号改成 16，启动台 5 行", chat: chat)
        try FileManager.default.createDirectory(at: f.persistence.fileURL, withIntermediateDirectories: true)
        let result = try await config.apply(plan, action: action, chat: chat, recordID: UUID(), check: {})
        XCTAssertTrue(result.failed)
        XCTAssertTrue(result.localOnly)
        XCTAssertFalse(result.summary.contains(f.persistence.fileURL.path))
        XCTAssertEqual(TerminalPreferences(defaults: f.defaults).fontSize, 14)
        XCTAssertEqual(f.repository.library.layout.rows, 4)
        XCTAssertNil(chat.configUndo)
    }

    func testReadSharesOnlyPublicValuesWithTheModel() async throws {
        let f = try Fixture(self)
        let config = AIChatConfiguration(f.fields)
        let chat = AIChatSession(AIChatConversation())
        f.terminal.preferences.customDirectory = "/private/local/project"
        let json = #"{"fields":[{"key":"terminal.customDirectory"},{"key":"terminal.fontSize"}]}"#
        let action = try AIChatToolAction(call: .init(id: "read", name: "read_settings", arguments: json),
                                          allowed: [.readSettings])
        let plan = try config.plan(action, question: "查看自定义目录和终端字号", chat: chat)
        XCTAssertFalse(plan.hasRisk)
        let result = try await config.apply(plan, action: action, chat: chat, recordID: UUID(), check: {})
        XCTAssertFalse(result.failed)
        XCTAssertFalse(result.summary.contains(f.terminal.preferences.customDirectory))
        XCTAssertTrue(result.summary.contains("14"))
        XCTAssertNil(chat.configUndo)
    }
}
