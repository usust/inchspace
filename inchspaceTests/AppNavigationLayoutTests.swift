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

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}

private final class PageNavigationFixture: ObservableObject {
    @Published var selection: SidebarDestination = .overview
    var visits: [SidebarDestination: Int] = [:]
    var appearances: [SidebarDestination] = []
    var libraryVisible = false
    var pageEnabled = true
}

private struct PageNavigationHost: View {
    @ObservedObject var navigation: PageNavigationFixture

    var body: some View {
        AppNavigationShell(selection: $navigation.selection) { destination in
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
