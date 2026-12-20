import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
private final class PetNavigationState: ObservableObject {
    // Keep the XCTest host's main window from also executing this window's deferred actions.
    let routeCenter = NotificationCenter()
    @Published var selection = SidebarDestination.environmentVariables
    @Published var dirty = true
    var editsObserved = false
    var visits: [UUID] = []
    var launches: [SidebarDestination] = []
}

private struct PetDraftEditor: View {
    @ObservedObject var nav: PetNavigationState
    @State private var marker = UUID()
    var body: some View {
        Text("Local draft").onAppear { nav.visits.append(marker) }
            .preference(key: UnsavedInlineEdits.self, value: nav.dirty)
    }
}

private struct PetNavigationHost: View {
    @ObservedObject var nav: PetNavigationState
    var body: some View {
        AppNavigationShell(selection: $nav.selection, routeCenter: nav.routeCenter) { tool in
            if tool == .environmentVariables {
                PetDraftEditor(nav: nav).onPreferenceChange(UnsavedInlineEdits.self) { if $0 { nav.editsObserved = true } }
            } else { Text(tool.title) }
        }
    }
}

private struct PetTestKeyStore: TerminalAIKeyStore {
    func apiKey(account: String) throws -> String { "" }
    func saveAPIKey(_ key: String, account: String) throws { XCTFail("No changes expected") }
    func deleteAPIKey(account: String) throws { XCTFail("No changes expected") }
}

private actor PanelMailbox: PetMailClient {
    var arrival: Date?
    func unreadIDs(since: Date) -> [Int]? {
        if arrival == nil { arrival = .now }
        return [12]
    }
    func header(id: Int) -> PetMailMessage {
        PetMailMessage(id: id, accountID: "example", account: "Mock account", sender: "Sample sender", subject: "Private", receivedAt: arrival ?? .now)
    }
    func perform(_ action: PetMailAction, on message: PetMailMessage) { XCTFail("No mailbox actions expected") }
}

private final class PanelAudio: PetOutputMonitoring {
    func start(_ onChange: @escaping @MainActor (PetAudioOutput) -> Void) { onChange(.init(uid: "demo", name: "Private", kind: .speaker)) }
    func stop() {}
}

@MainActor
final class PetWorkspaceTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let name = "PetWorkspaceTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testNavigationFromPetWaitsBeforeTakingActionOrDiscardingDraft() throws {
        try exerciseNavigation(edited: true, to: .runner, via: .pet)
    }

    func testPlainToolRequestAlsoProtectsDraft() throws {
        try exerciseNavigation(edited: true, to: .runner, via: .plain)
    }

    func testAllowedNavigationRunsOnce() throws {
        try exerciseNavigation(edited: false, to: .runner, via: .pet)
    }

    func testTerminalRequestWaitsForDraftConfirmation() throws {
        try exerciseNavigation(edited: true, to: .terminal, via: .request)
    }

    func testTerminalRequestRunsOnceAfterNavigation() throws {
        try exerciseNavigation(edited: false, to: .terminal, via: .request)
    }

    func testFileSyncRequestWaitsForDraftConfirmation() throws {
        try exerciseNavigation(edited: true, to: .fileSync, via: .request)
    }

    func testFileSyncRequestRunsOnceAfterNavigation() throws {
        try exerciseNavigation(edited: false, to: .fileSync, via: .request)
    }

    private enum NavigationSource { case pet, plain, request }

    private func exerciseNavigation(edited: Bool, to destination: SidebarDestination, via source: NavigationSource) throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No window server")
        let nav = PetNavigationState()
        nav.dirty = edited
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 736), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentViewController = NSHostingController(rootView: PetNavigationHost(nav: nav).defaultAppStorage(try defaults()))
        defer { window.close() }
        func settle() {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        settle()
        XCTAssertEqual(nav.editsObserved, edited)
        let first = try XCTUnwrap(nav.visits.first)
        // Record which page was selected at the instant a tool would create a session or draft.
        let perform: @MainActor () -> Void = { nav.launches.append(nav.selection) }
        switch source {
        case .request:
            WorkspaceRoute.request(destination, center: nav.routeCenter, perform: perform)
        case .pet:
            let request = WorkspaceRoute(destination: destination, perform: perform)
            nav.routeCenter.post(name: .inchspaceGoToTool, object: request)
        case .plain:
            nav.routeCenter.post(name: .inchspaceGoToTool, object: destination)
        }
        settle()
        XCTAssertEqual(nav.selection, edited ? .environmentVariables : destination)
        XCTAssertEqual(nav.launches, edited || source == .plain ? [] : [destination])
        XCTAssertEqual(nav.visits, [first])
    }

    func testDraftPrefillNeverReplacesTextOrStartsGeneration() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = TerminalAISettings(defaults: try defaults(), keyStore: PetTestKeyStore())
        let store = AIChatStore(database: AIChatPersistence(fileURL: folder.appending(path: "fixture.sqlite")))
        await store.preparePetDraft("First draft", settings: settings)
        let first = try XCTUnwrap(store.selected)
        XCTAssertEqual(first.info.draft, "First draft")
        await store.preparePetDraft("Second draft", settings: settings)
        let second = try XCTUnwrap(store.selected)
        XCTAssertFalse(first === second)
        XCTAssertEqual(first.info.draft, "First draft")
        XCTAssertEqual(second.info.draft, "Second draft")
        XCTAssertNil(second.generation)
        XCTAssertTrue(second.messages.isEmpty)
        store.flushDraft(in: second)
    }

    func testRealPanelMasksContentRespectsHoverAndResumesMailAfterMeeting() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No window server")
        let preferences = try defaults()
        let alerts = PetAlertSink(defaults: preferences, factory: { _, _ in nil })
        alerts.setEnabled(.calendar, true)
        alerts.setEnabled(.downloads, true)
        alerts.options.menu = [.privacy, .settings]
        let pet = DesktopPetController(defaults: preferences, monitor: PanelAudio(), mailClient: PanelMailbox(), alerts: alerts)
        pet.mailAlerts.setEnabled(true)
        pet.setEnabled(true)
        defer { pet.setEnabled(false) }
        let panel = try XCTUnwrap(pet.panel)
        for _ in 0..<60 where panel.childWindows?.isEmpty != false { try await Task.sleep(for: .milliseconds(20)) }
        let bubble = try XCTUnwrap(panel.childWindows?.first as? PetMailBubble)
        let notice = try XCTUnwrap(pet.mailAlerts.notice)
        XCTAssertEqual(bubble.frame.width, 308)
        pet.mailAlerts.hover(true, notice: notice)
        let meeting = PetAlert(kind: .calendar, title: "Private meeting")
        alerts.post(meeting)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(bubble.frame.width, 308)
        pet.mailAlerts.hover(false, notice: notice)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(bubble.frame.width, 332)
        XCTAssertEqual(pet.mailAlerts.notice, notice)
        let menu = try XCTUnwrap(pet.makeMenu())
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["只显示图标", "桌面宠物设置"])
        menu.performActionForItem(at: 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(alerts.options.privateMode)
        XCTAssertEqual(bubble.frame.width, 104)
        XCTAssertTrue(panel.contentView?.toolTip?.isEmpty ?? true)
        alerts.respond(to: meeting.id)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(bubble.frame.width, 104)
        pet.run(.privacy)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(bubble.frame.width, 308)
        XCTAssertEqual(pet.mailAlerts.notice, notice)
    }
}
