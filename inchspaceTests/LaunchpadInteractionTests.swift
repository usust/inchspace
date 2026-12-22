import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class LaunchpadInteractionTests: XCTestCase {
    func testToolSearchOpensSavedAppsWithoutChangingGroupsOrOtherCategories() throws {
        let groupID = UUID()
        let notes = LaunchItem(name: "我的笔记", category: .application,
                               target: .application(bundleIdentifier: "", path: "/Fixture/Notes.app"), groupID: groupID)
        let calculator = LaunchItem(name: "计算器", category: .application,
                                    target: .application(bundleIdentifier: "", path: "/Fixture/Calculator.app"),
                                    orderIndex: 1, groupID: groupID)
        let group = LaunchGroup(id: groupID, name: "常用", category: .application, itemIDs: [notes.id, calculator.id])
        let directory = LaunchItem(name: "项目", category: .directory, target: .directory(path: "/Fixture/Projects"))
        let saved = LaunchpadLibrary(items: [calculator, notes, directory], groups: [group])
        let host = try makeHost(page: .archiveCleaner, saved: saved)
        defer { host.close() }

        let search = try host.searchTools("启动台")
        XCTAssertEqual(search.delegate?.control?(search, textView: NSTextView(),
                                                 doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        host.waitForFavorites(count: 2)
        XCTAssertEqual(host.repository.library, saved)
        XCTAssertEqual(try host.persistence.load(), saved)
    }

    func testInvokingLaunchpadAgainReturnsFromOtherCategoriesToAppFavorites() throws {
        let host = try makeHost()
        defer { host.close() }
        host.waitForFavorites(count: 0)

        for category in ["目录", "网站"] {
            let picker = try XCTUnwrap(host.categoryPicker)
            let labels = (0..<picker.segmentCount).map { picker.label(forSegment: $0) ?? "" }
            XCTAssertEqual(labels, ["应用收藏", "目录", "网站"])
            let index = try XCTUnwrap(labels.firstIndex(of: category))
            picker.selectedSegment = index
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            host.wait { !host.visibility.isLaunchpadActive && host.window.subtitle.hasPrefix("已收藏 0 个\(category)") }
            host.invokeLaunchpad()
            host.waitForFavorites(count: 0)
            XCTAssertEqual(host.categoryPicker?.selectedSegment, 0)
        }
    }

    func testInvokingLaunchpadOverToolSearchLeavesAnEmptyLibraryEmpty() throws {
        let host = try makeHost()
        defer { host.close() }
        host.waitForFavorites(count: 0)
        _ = try host.searchTools("SFTP")
        XCTAssertEqual(host.visibility.shortcutAction(isMainWindowFrontmost: true), .showLaunchpad)
        host.invokeLaunchpad()
        host.waitForFavorites(count: 0)
        XCTAssertEqual(host.visibility.shortcutAction(isMainWindowFrontmost: true), .hide)
        XCTAssertEqual(host.repository.library, LaunchpadLibrary())
        XCTAssertNil(try host.persistence.load())
    }

    func testLocalSearchFindsGroupedAndOtherCategoryEntriesWithoutReordering() throws {
        let groupID = UUID()
        let notes = LaunchItem(name: "项目笔记", category: .application,
                               target: .application(bundleIdentifier: "", path: "/Fixture/Notes.app"), groupID: groupID)
        let calculator = LaunchItem(name: "计算器", category: .application,
                                    target: .application(bundleIdentifier: "", path: "/Fixture/Calculator.app"),
                                    orderIndex: 1, groupID: groupID)
        let group = LaunchGroup(id: groupID, name: "常用", category: .application, itemIDs: [notes.id, calculator.id])
        let directory = LaunchItem(name: "项目资料", category: .directory, target: .directory(path: "/Fixture/Projects"))
        let saved = LaunchpadLibrary(items: [notes, calculator, directory], groups: [group])
        let host = try makeHost(saved: saved)
        defer { host.close() }
        host.waitForFavorites(count: 2)
        XCTAssertEqual(saved.searchEntries(matching: ["常用", "笔记"]).map(\.id), [.shortcut(notes.id, .application)])
        let field = try XCTUnwrap(host.localSearch)
        field.stringValue = "项目"
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        host.wait { !host.visibility.isLaunchpadActive }
        XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))), true)
        XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        host.waitForFavorites(count: 2)

        NotificationCenter.default.post(name: .inchspaceGoToTool, object: WorkspaceRoute(destination: .workspace) {
            host.repository.requestedReview = directory.id
        })
        host.wait { field.stringValue == directory.name }
        XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        host.wait { host.categoryPicker?.selectedSegment == 1 && field.stringValue.isEmpty }
        host.invokeLaunchpad()
        host.waitForFavorites(count: 2)
        XCTAssertEqual(host.repository.library, saved)
        XCTAssertEqual(try host.persistence.load(), saved)
    }

    func testReplacingABrokenBookmarkKeepsItsNameAndIdentity() throws {
        var item = LaunchItem(name: "收藏目录", category: .directory, target: .directory(path: "/Fixture/Old"))
        item.isAvailable = false
        let host = try makeHost(saved: .init(items: [item]))
        defer { host.close() }
        let replacement = LaunchTarget.directory(path: "/Fixture/New")
        try host.repository.updateItem(id: item.id, target: replacement, bookmarkData: Data([1]))
        let updated = try XCTUnwrap(host.repository.item(withID: item.id))
        XCTAssertEqual(updated.target, replacement)
        XCTAssertEqual(updated.name, item.name)
        XCTAssertFalse(updated.isAvailable, "Updating the target alone does not verify authorization.")
        host.repository.markOpened(itemID: item.id)
        XCTAssertEqual(host.repository.item(withID: item.id)?.isAvailable, true)
    }

    private func makeHost(page: SidebarDestination = .workspace, saved: LaunchpadLibrary? = nil) throws -> LaunchpadTestWindow {
        let suite = "inchspace.LaunchpadInteraction.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        defaults.set(page.rawValue, forKey: "navigation.destination")
        // An older build may have stored a different category.
        defaults.set(LaunchItemCategory.website.rawValue, forKey: "launchpad.category")
        let persistence = LaunchpadPersistenceService(fileURL: folder.appending(path: "launchpad.json"))
        if let saved { try persistence.save(saved) }
        return LaunchpadTestWindow(defaults: defaults, persistence: persistence)
    }
}

private struct LaunchpadTestContent: View {
    @AppStorage("navigation.destination") private var page: SidebarDestination = .overview
    let repository: LaunchpadRepository

    var body: some View {
        AppNavigationShell(selection: $page) { destination in
            if destination == .workspace {
                WorkbenchView(repository: repository, openItem: { item in
                    XCTFail("Navigating to favorites unexpectedly opened \(item.name)")
                    return .init(runningApplication: nil, bundleIdentifier: nil)
                })
            } else {
                Text(destination.title)
            }
        }
    }
}

@MainActor
private final class LaunchpadTestWindow {
    let window: NSWindow
    let persistence: LaunchpadPersistenceService
    let repository: LaunchpadRepository
    let visibility: AppVisibilityController

    init(defaults: UserDefaults, persistence: LaunchpadPersistenceService) {
        self.persistence = persistence
        repository = LaunchpadRepository(persistence: persistence)
        visibility = AppVisibilityController(preferences: AppWindowPreferences(defaults: defaults))
        let frame = NSRect(x: 0, y: 0, width: 1280, height: 840)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let root = LaunchpadTestContent(repository: repository).environmentObject(visibility).defaultAppStorage(defaults)
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.toolbarStyle = .unified
        window.contentViewController = controller
        window.setContentSize(frame.size)
    }

    func close() {
        XCTAssertFalse(window.isVisible)
        window.contentViewController = nil
        window.close()
    }

    private var libraryVisible: Bool { window.toolbar?.items.contains { $0.itemIdentifier.rawValue == "close-library" } == true }
    private var toolSearch: NSSearchField? {
        let item = window.toolbar?.items.first { $0.itemIdentifier.rawValue == "overview-search" }
        return firstView(NSSearchField.self, in: item?.view)
    }
    var categoryPicker: NSSegmentedControl? { firstView(NSSegmentedControl.self, in: window.contentView) }
    var localSearch: NSSearchField? { firstView(NSSearchField.self, in: window.contentView) }

    private func firstView<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = firstView(type, in: child) { return match }
        }
        return nil
    }

    func searchTools(_ query: String) throws -> NSSearchField {
        wait { toolSearch?.delegate != nil }
        let field = try XCTUnwrap(toolSearch)
        field.stringValue = query
        XCTAssertTrue(field.sendAction(field.action, to: field.target))
        wait { libraryVisible && !visibility.isLaunchpadActive }
        return field
    }

    func invokeLaunchpad() {
        NotificationCenter.default.post(name: .inchspaceGoToTool, object: SidebarDestination.workspace)
    }

    func waitForFavorites(count: Int, file: StaticString = #filePath, line: UInt = #line) {
        wait(file: file, line: line) {
            !libraryVisible && visibility.isLaunchpadActive && toolSearch?.stringValue == "" && localSearch?.stringValue == "" &&
                window.title == SidebarDestination.workspace.title && window.subtitle.hasPrefix("已收藏 \(count) 个应用")
        }
        XCTAssertNil(localSearch?.currentEditor(), file: file, line: line)
    }

    func wait(file: StaticString = #filePath, line: UInt = #line, until ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if ready() { return }
        } while Date() < deadline
        XCTFail("Launchpad did not settle for \(window.title) / \(window.subtitle)", file: file, line: line)
    }
}
