import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class AppNavigationLayoutTests: XCTestCase {
    func testSwitchingDestinationsInstallsOnlyTheActiveToolbar() {
        let navigation = PageNavigationFixture()
        let window = makeWindow(for: navigation, size: NSSize(width: 1000, height: 600))
        defer { window.close() }

        func verify(_ destination: SidebarDestination, visits: Int) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(window.title, destination.title)
            XCTAssertEqual(navigation.visits[destination], visits)
            let actions = window.toolbar?.items.map(\.itemIdentifier.rawValue).filter { $0.hasPrefix("test-action-") }
            XCTAssertEqual(actions, ["test-action-" + destination.rawValue])
        }

        verify(.overview, visits: 1)
        navigation.selection = .terminal
        verify(.terminal, visits: 1)
        navigation.selection = .overview
        verify(.overview, visits: 1)
        navigation.selection = .terminal
        verify(.terminal, visits: 1)
    }

    func testSidebarSwitchesAndClosesPagesWithoutActivatingBackgroundPage() throws {
        let navigation = PageNavigationFixture()
        navigation.selection = .radixCalculator
        let window = makeWindow(for: navigation)
        defer { window.close() }
        window.orderBack(nil)
        waitForLayout(in: window) { navigation.appearances.last == .radixCalculator }
        for page in [SidebarDestination.remoteFiles, .terminal, .radixCalculator] {
            navigation.selection = page
            waitForLayout(in: window) { navigation.appearances.last == page }
        }

        let previousVisits = navigation.appearances
        try clickPage(1, close: true, in: window)
        XCTAssertEqual(navigation.selection, .radixCalculator)
        XCTAssertEqual(navigation.appearances, previousVisits)
        try clickPage(1, in: window)
        waitForLayout(in: window) { navigation.selection == .terminal }
        try clickPage(1, close: true, in: window)
        waitForLayout(in: window) { navigation.selection == .radixCalculator }
        try clickPage(0, close: true, in: window)
        waitForLayout(in: window) { navigation.selection == .overview }
        XCTAssertNil(openPageScrollView(in: window))
    }

    func testCancelClosingDirtyPageKeepsItOpenUntilConfirmed() throws {
        let navigation = PageNavigationFixture()
        navigation.selection = .terminal
        navigation.dirtyPage = .environmentVariables
        let window = makeWindow(for: navigation)
        defer { window.close() }
        window.orderBack(nil)
        waitForLayout(in: window) { navigation.appearances.last == .terminal }
        navigation.selection = .environmentVariables
        waitForLayout(in: window) { navigation.appearances.last == .environmentVariables }

        func choose(_ title: String) throws {
            try clickPage(1, close: true, in: window)
            waitForLayout(in: window) { window.attachedSheet != nil }
            XCTAssertEqual(navigation.selection, .environmentVariables)
            let sheet = try XCTUnwrap(window.attachedSheet?.contentView)
            let button = try XCTUnwrap(descendants(of: sheet).compactMap { $0 as? NSButton }.first { $0.title == title })
            button.performClick(nil)
            waitForLayout(in: window) { window.attachedSheet == nil }
        }

        try choose("继续编辑")
        XCTAssertEqual(navigation.appearances, [.terminal, .environmentVariables])
        try choose("放弃更改并关闭页面")
        waitForLayout(in: window) { navigation.selection == .terminal }
    }

    func testLongListRevealsNewAndReselectedPagesInShortWindow() throws {
        let navigation = PageNavigationFixture()
        let window = makeWindow(for: navigation, size: NSSize(width: 1100, height: 568))
        defer { window.close() }
        waitForLayout(in: window) { navigation.appearances.last == .overview }
        for page in OverviewToolLibrary.matches("") {
            navigation.selection = page
            waitForLayout(in: window) { navigation.appearances.last == page }
        }
        let list = try XCTUnwrap(openPageScrollView(in: window))
        let document = try XCTUnwrap(list.documentView)
        XCTAssertGreaterThan(document.bounds.height, list.bounds.height)
        waitForLayout(in: window) { list.documentVisibleRect.maxY >= document.bounds.maxY - 1 }
        list.contentView.scroll(to: .zero)
        list.reflectScrolledClipView(list.contentView)
        XCTAssertEqual(list.documentVisibleRect.minY, 0, accuracy: 1)
        let count = navigation.appearances.count
        NotificationCenter.default.post(name: .inchspaceGoToTool, object: navigation.selection)
        waitForLayout(in: window) { list.documentVisibleRect.maxY >= document.bounds.maxY - 1 }
        XCTAssertEqual(navigation.appearances.count, count)
    }

    func testClosingPageUnderSearchKeepsQueryAndReturnsToItsNeighbor() throws {
        let navigation = PageNavigationFixture()
        navigation.selection = .terminal
        let window = makeWindow(for: navigation)
        defer { window.close() }
        window.orderBack(nil)
        waitForLayout(in: window) { navigation.appearances.last == .terminal }
        navigation.selection = .radixCalculator
        waitForLayout(in: window) { navigation.appearances.last == .radixCalculator }
        let field = try XCTUnwrap(toolbarSearchFields(in: window).first)
        field.stringValue = "SFTP"
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        waitForLayout(in: window) { navigation.libraryVisible }
        try clickPage(1, close: true, in: window)
        waitForLayout(in: window) { navigation.selection == .terminal }
        XCTAssertTrue(navigation.libraryVisible)
        XCTAssertEqual(field.stringValue, "SFTP")
        XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(),
            doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        waitForLayout(in: window) { !navigation.libraryVisible && navigation.pageEnabled }
        XCTAssertEqual(navigation.selection, .terminal)
    }

    func testEveryDestinationUsesTheSameSidebarAndOneToolbarSearch() throws {
        let navigation = PageNavigationFixture()
        let window = makeWindow(for: navigation)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        var initialSidebar: NSScrollView?

        for destination in SidebarDestination.allCases + [.overview] {
            navigation.selection = destination
            let actionID = "test-action-" + destination.rawValue
            waitForLayout(in: window) {
                window.toolbar?.items.contains { $0.itemIdentifier.rawValue == actionID } == true &&
                    self.toolbarSearchFields(in: window).first?.delegate != nil
            }
            XCTAssertEqual(window.title, destination.title)
            XCTAssertEqual(window.subtitle, destination.summary)
            let split = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSSplitView }.first)
            let sidebar = try XCTUnwrap(sidebarScrollView(in: split))
            if initialSidebar == nil { initialSidebar = sidebar }
            XCTAssertTrue(sidebar === initialSidebar, destination.title)
            let column = try XCTUnwrap(split.arrangedSubviews.first)
            XCTAssertFalse(descendants(of: column).contains { $0 is NSSearchField }, destination.title)
            let ids = try XCTUnwrap(window.toolbar).items.map(\.itemIdentifier.rawValue)
            XCTAssertEqual(ids.filter { $0 == "workspace-title" }.count, 1, destination.title)
            XCTAssertEqual(ids.filter { $0 == "overview-search" }.count, 1, destination.title)
            XCTAssertEqual(toolbarSearchFields(in: window).count, 1, destination.title)
            XCTAssertEqual(ids.contains("overview-options"), destination == .overview, destination.title)
            XCTAssertEqual(ids.contains("workspace-pin"), destination.section != nil, destination.title)
            XCTAssertEqual(ids.contains("workspace-library"), [.workspace, .aiChat].contains(destination), destination.title)
            XCTAssertEqual(ids.filter { $0.hasPrefix("test-action-") }, [actionID], destination.title)
        }
    }

    func testToolSearchRestoresTheCurrentPageWithoutRecreatingItAndOpensOtherResults() throws {
        let navigation = PageNavigationFixture()
        let original = SidebarDestination.archiveCleaner
        navigation.selection = original
        let window = makeWindow(for: navigation)
        defer { window.close() }
        waitForLayout(in: window) { self.toolbarSearchFields(in: window).first?.delegate != nil }
        let field = try XCTUnwrap(toolbarSearchFields(in: window).first)

        func edit(_ text: String) {
            field.stringValue = text
            XCTAssertTrue(field.sendAction(field.action, to: field.target))
            waitForLayout(in: window) { navigation.libraryVisible == !text.isEmpty && navigation.pageEnabled == text.isEmpty }
            XCTAssertTrue(toolbarSearchFields(in: window).first === field)
            let ids = window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
            XCTAssertEqual(ids.filter { $0 == "workspace-title" }.count, 1)
            XCTAssertEqual(ids.contains("close-library"), !text.isEmpty)
            XCTAssertEqual(ids.contains("workspace-pin"), text.isEmpty)
            XCTAssertEqual(navigation.selection, original)
        }
        func pressReturn() {
            XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(),
                                                    doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        }
        func verifyRestored() {
            waitForLayout(in: window) { !navigation.libraryVisible && navigation.pageEnabled && field.stringValue.isEmpty }
            XCTAssertEqual(navigation.selection, original)
            XCTAssertEqual(window.title, original.title)
            XCTAssertEqual(navigation.appearances, [original])
        }

        edit("SFTP")
        edit("")
        verifyRestored()
        edit("SFTP")
        XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(),
                                                doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        verifyRestored()
        edit(original.title)
        pressReturn()
        verifyRestored()
        edit("SFTP")
        NotificationCenter.default.post(name: .inchspaceGoToTool, object: original)
        verifyRestored()
        edit("SFTP")
        pressReturn()
        waitForLayout(in: window) {
            navigation.appearances.last == .remoteFiles && !navigation.libraryVisible &&
                self.toolbarSearchFields(in: window).first?.stringValue == ""
        }
        XCTAssertEqual(navigation.selection, .remoteFiles)
        XCTAssertEqual(navigation.appearances, [original, .remoteFiles])
        XCTAssertEqual(window.title, SidebarDestination.remoteFiles.title)
    }

    func testToolboxSearchWaitsForDirtyPageConfirmationAndCanSwitchInPlace() throws {
        let navigation = PageNavigationFixture()
        let model = DeveloperToolbox()
        model.input = "[123]"
        navigation.routeCenter = NotificationCenter()
        navigation.sources = try makeSearchSources(toolbox: model)
        navigation.selection = .environmentVariables
        navigation.dirtyPage = .environmentVariables
        let window = makeWindow(for: navigation)
        defer { window.close() }
        window.orderBack(nil)
        waitForLayout(in: window) { navigation.appearances.last == .environmentVariables }

        func submit(_ text: String) throws {
            let field = try XCTUnwrap(toolbarSearchFields(in: window).first)
            field.stringValue = text
            XCTAssertTrue(field.sendAction(field.action, to: field.target))
            waitForLayout(in: window) { navigation.libraryVisible }
            XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(),
                doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        }
        func choose(_ title: String) throws {
            waitForLayout(in: window) { window.attachedSheet != nil }
            XCTAssertEqual(navigation.selection, .environmentVariables)
            XCTAssertEqual(model.mode, .json)
            let sheet = try XCTUnwrap(window.attachedSheet?.contentView)
            let button = try XCTUnwrap(descendants(of: sheet).compactMap { $0 as? NSButton }.first { $0.title == title })
            button.performClick(nil)
            waitForLayout(in: window) { window.attachedSheet == nil && !navigation.libraryVisible }
        }

        try submit("CSV")
        try choose("继续编辑")
        XCTAssertEqual(navigation.selection, .environmentVariables)
        XCTAssertEqual(model.mode, .json)
        // A settings search delivers the same typed target through the window's notification center.
        let target = try XCTUnwrap(SettingsSearchEntry.matches("ISO 8601").first?.target)
        WorkspaceRoute.review(target, center: navigation.routeCenter)
        try choose("放弃更改并打开开发工具箱")
        waitForLayout(in: window) { navigation.appearances.last == .toolbox && model.mode == .time }
        model.isoTime = "unfinished"
        try submit("列表运算")
        waitForLayout(in: window) { !navigation.libraryVisible && model.mode == .lists }
        try submit("开发工具箱")
        waitForLayout(in: window) { !navigation.libraryVisible }
        XCTAssertEqual(model.mode, .lists)
        XCTAssertEqual(navigation.appearances, [.environmentVariables, .toolbox])
        XCTAssertEqual(model.isoTime, "unfinished")
        XCTAssertEqual(model.json, "[123]")
    }

    func testOversizedDetailDoesNotMoveSidebarWhenWindowShrinks() {
        let host = NSHostingView(rootView: AppNavigationShell(selection: .constant(.pythonEnvironments)) { _ in
            HStack {
                Text("Oversized detail")
                Spacer()
            }
            .frame(minWidth: 1600, minHeight: 900)
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        var initialSidebar: NSRect?
        var initialDocumentX: CGFloat?
        for width: CGFloat in [1180, 1020, 1500, 1000, 1180] {
            window.setContentSize(NSSize(width: width, height: 800))
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.width, width, accuracy: 1)
            guard let split = descendants(of: host).compactMap({ $0 as? NSSplitView }).first,
                  let sidebar = sidebarScrollView(in: split),
                  let document = sidebar.documentView else {
                XCTFail("Sidebar list must be present")
                return
            }
            let frame = sidebar.convert(sidebar.bounds, to: host)
            let documentFrame = document.convert(document.bounds, to: host)
            XCTAssertGreaterThanOrEqual(frame.minX, -1)
            XCTAssertGreaterThanOrEqual(documentFrame.minX, -1)
            if let initialSidebar, let initialDocumentX {
                XCTAssertEqual(frame.minX, initialSidebar.minX, accuracy: 1)
                XCTAssertEqual(frame.width, initialSidebar.width, accuracy: 1)
                XCTAssertEqual(documentFrame.minX, initialDocumentX, accuracy: 1)
            } else {
                initialSidebar = frame
                initialDocumentX = documentFrame.minX
            }
        }
        window.setContentSize(NSSize(width: 1180, height: 800))
        host.layoutSubtreeIfNeeded()
        guard let split = descendants(of: host).compactMap({ $0 as? NSSplitView }).first,
              let sidebar = sidebarScrollView(in: split) else {
            XCTFail("Navigation split view must be present")
            return
        }
        split.setPosition(205, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let narrowWidth = sidebar.bounds.width
        split.setPosition(270, ofDividerAt: 0)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertGreaterThan(sidebar.bounds.width, narrowWidth + 30)
    }

    private func makeWindow(for navigation: PageNavigationFixture, size: NSSize = NSSize(width: 1280, height: 840)) -> NSWindow {
        let suite = "PageNavigationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.toolbarStyle = .unified
        window.contentViewController = NSHostingController(rootView: PageNavigationHost(navigation: navigation)
            .defaultAppStorage(defaults))
        window.setContentSize(size)
        return window
    }

    private func waitForLayout(in window: NSWindow, file: StaticString = #filePath, line: UInt = #line, until ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            if ready() { return }
        } while Date() < deadline
        XCTFail("Navigation did not settle for \(window.title) / \(window.subtitle)", file: file, line: line)
    }

    private func toolbarSearchFields(in window: NSWindow) -> [NSSearchField] {
        let items = window.toolbar?.items.filter { $0.itemIdentifier.rawValue == "overview-search" } ?? []
        return items.compactMap(\.view).flatMap { [$0] + descendants(of: $0) }.compactMap { $0 as? NSSearchField }
    }

    private func sidebarScrollView(in split: NSSplitView) -> NSScrollView? {
        guard let sidebar = split.arrangedSubviews.first else { return nil }
        return descendants(of: sidebar).compactMap { $0 as? NSScrollView }.first
    }

    private func openPageScrollView(in window: NSWindow) -> NSScrollView? {
        guard let host = window.contentView,
              let split = descendants(of: host).compactMap({ $0 as? NSSplitView }).first,
              let sidebar = split.arrangedSubviews.first else { return nil }
        return descendants(of: sidebar).compactMap { $0 as? NSScrollView }.first { !($0.documentView is NSTableView) }
    }

    private func clickPage(_ row: Int, close: Bool = false, in window: NSWindow) throws {
        let list = try XCTUnwrap(openPageScrollView(in: window))
        let frame = list.convert(list.bounds, to: nil)
        // Use the two separate hit areas in a regular-height sidebar.
        let point = NSPoint(x: close ? frame.maxX - 34 : frame.midX, y: frame.maxY - 19 - 38 * CGFloat(row))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}

private final class PageNavigationFixture: ObservableObject {
    @Published var selection: SidebarDestination = .overview
    var sources: WorkspaceSources?
    var routeCenter = NotificationCenter.default
    var dirtyPage: SidebarDestination?
    var visits: [SidebarDestination: Int] = [:]
    var appearances: [SidebarDestination] = []
    var libraryVisible = false
    var pageEnabled = true
}

private struct PageNavigationHost: View {
    @ObservedObject var navigation: PageNavigationFixture

    var body: some View {
        AppNavigationShell(selection: $navigation.selection, routeCenter: navigation.routeCenter, sources: navigation.sources) { destination in
            RouteFixturePage(destination: destination, navigation: navigation)
        }
    }
}

private struct RouteFixturePage: WorkspacePage {
    let destination: SidebarDestination
    let navigation: PageNavigationFixture
    @Environment(\.overviewLibrary) private var library
    @Environment(\.isEnabled) private var isEnabled
    @State private var visits = 0

    var pageContent: some View {
        Text(destination.title)
            .preference(key: UnsavedInlineEdits.self, value: destination == navigation.dirtyPage)
            .appWindowToolbar(destination, subtitle: destination.summary) { EmptyView() }
            .toolbar {
                ToolbarItem(id: "test-action-" + destination.rawValue, placement: .primaryAction) {
                    Button(destination.title) {}
                }
            }
            .onAppear {
                visits += 1
                navigation.visits[destination] = visits
                navigation.appearances.append(destination)
            }
            .onChange(of: library.wrappedValue.isVisible, initial: true) { _, visible in
                navigation.libraryVisible = visible
            }
            .onChange(of: isEnabled, initial: true) { _, enabled in navigation.pageEnabled = enabled }
    }
}
