import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ArchiveLayoutTests: XCTestCase {
    func testOneTimeOnboardingPersistsPausedMonitoring() throws {
        let suite = "ArchiveLayoutTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ArchiveViewModel(defaults: defaults)
        model.finishOnboarding(watching: false)
        XCTAssertEqual(defaults.object(forKey: "archive.autopilot.watching") as? Bool, false)
        XCTAssertFalse(model.isWatching)
        XCTAssertFalse(model.isRunning)
    }

    func testDefaultWindowCanShowBrowserAndInspector() {
        XCTAssertEqual(ArchiveWorkbenchLayout.wideMinimumWidth, 980)
        XCTAssertFalse(ArchiveWorkbenchLayout.isWide(width: 979))
        XCTAssertTrue(ArchiveWorkbenchLayout.isWide(width: 980))
        XCTAssertTrue(ArchiveWorkbenchLayout.isWide(width: 1280 - 230))
        XCTAssertGreaterThanOrEqual(980 - ArchiveWorkbenchLayout.sideWidth - 1, ArchiveWorkbenchLayout.browserMinimumWidth)
    }

    func testLegendFitsInsideCompactPopover() {
        let size = NSHostingView(rootView: ArchiveBadgeLegend()).fittingSize
        XCTAssertGreaterThan(size.height, 0)
        XCTAssertLessThan(size.width, 320)
        XCTAssertLessThan(size.height, 300)
    }

    func testExclusionEditorFitsInCompactWindow() throws {
        let suite = "ArchiveLayoutTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ArchiveViewModel(defaults: defaults)
        let host = NSHostingView(rootView: ArchiveExclusionSheet(model: model))
        let size = host.fittingSize
        XCTAssertGreaterThan(size.height, 350)
        XCTAssertLessThanOrEqual(size.width, 540)
        XCTAssertLessThanOrEqual(size.height, 530)
        XCTAssertFalse(model.isReady)
    }

    func testLongSubtitleDoesNotIncreaseHeaderHeight() throws {
        let longSubtitle = String(repeating: "/很长的工作区路径/文件夹 · local-model-name-", count: 100)
        // Widths represent the content area with a sidebar open, hidden, and a wide window.
        for width: CGFloat in [619, 660, 900, 1180, 1500] {
            let short = try headerSize(subtitle: "~/Downloads · model", width: width)
            let long = try headerSize(subtitle: longSubtitle, width: width)
            XCTAssertEqual(long.width, width, accuracy: 1)
            XCTAssertEqual(long.height, short.height, accuracy: 1)
            XCTAssertLessThan(long.height, 180)
        }
    }

    func testWorkbenchStaysWithinProposedViewportWithoutBootstrapping() {
        let suite = "ArchiveLayoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ArchiveViewModel(defaults: defaults)
        // Deliberately host the workbench, not ArchiveView: no task, persistence, watcher or run.
        for size in [CGSize(width: 660, height: 560), CGSize(width: 940, height: 800),
                     CGSize(width: 1180, height: 800), CGSize(width: 1500, height: 900)] {
            let host = NSHostingView(rootView: ArchiveWorkbenchView(model: model)
                .frame(width: size.width, height: size.height))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, size.width, accuracy: 1)
            XCTAssertEqual(host.fittingSize.height, size.height, accuracy: 1)
            XCTAssertFalse(model.isReady)
            XCTAssertFalse(model.isRunning)
            XCTAssertFalse(model.isWatching)
        }
    }

    func testPopulatedTableUsesFiniteViewport() {
        let suite = "ArchiveLayoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ArchiveViewModel(defaults: defaults)
        let items = (0..<200).map { index in
            ArchiveBrowserItem(path: "/inert-layout-fixture/\(index).txt", name: "文件 \(index).txt",
                               isDirectory: false, size: 100, modified: nil, kind: "文本",
                               entry: nil, stats: nil, folder: "")
        }
        for width: CGFloat in [620, ArchiveWorkbenchLayout.browserMinimumWidth, 1000] {
            let host = NSHostingView(rootView: ArchiveBrowserTable(model: model, items: items, showsFolder: false)
                .frame(width: width, height: 320))
            host.frame = CGRect(x: 0, y: 0, width: width, height: 320)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            XCTAssertEqual(host.fittingSize.height, 320, accuracy: 1)
            XCTAssertFalse(model.isRunning)
        }
    }

    func testSparseArchiveTableKeepsItsHeaderAndDisablesAlternatingRows() throws {
        let suite = "ArchiveLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ArchiveViewModel(defaults: defaults)
        let items = (1...3).map { index in
            ArchiveBrowserItem(path: "/fixture/\(index).txt", name: "\(index).txt", isDirectory: false,
                               size: 12, modified: nil, kind: "文本", entry: nil, stats: nil, folder: "")
        }
        for count in [0, 1, 3] {
            let host = NSHostingView(rootView: ArchiveBrowserTable(model: model, items: Array(items.prefix(count)), showsFolder: false))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 440),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let table = try XCTUnwrap(nativeTable(in: host))
            XCTAssertEqual(table.numberOfRows, count)
            XCTAssertNotNil(table.headerView)
            XCTAssertFalse(table.usesAlternatingRowBackgroundColors)
        }
    }

    private func nativeTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.nativeTable(in: $0) }.first
    }

    func testUnlimitedSubtitleReproducesExcessiveHeight() {
        let text = String(repeating: "长路径/文件夹/模型名称/", count: 100)
        let unlimited = NSHostingView(rootView: AppFeatureTitle("自动归档", subtitle: text).frame(width: 240))
        let limited = NSHostingView(rootView: AppFeatureTitle("自动归档", subtitle: text, subtitleLineLimit: 1)
            .frame(width: 240))
        XCTAssertGreaterThan(unlimited.fittingSize.height, 560)
        XCTAssertLessThan(limited.fittingSize.height, 100)
    }

    private func headerSize(subtitle: String, width: CGFloat) throws -> CGSize {
        var bodyHeight: CGFloat = 0
        let shell = AppNavigationShell(selection: .constant(.autoArchive)) { destination in
            Color.clear
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
                .appWindowToolbar(destination, subtitle: subtitle) {
                    Button("立即整理", systemImage: "sparkles") {}
                    Button("暂停", systemImage: "pause.fill") {}
                    Menu("归档选项", systemImage: "ellipsis") { Button("模型设置") {} }
                }
        }
        let host = NSHostingController(rootView: shell)
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: width, height: 560))
        defer { window.close() }
        host.view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertEqual(toolbar.items.filter { $0.itemIdentifier.rawValue == "workspace-title" }.count, 1)
        XCTAssertEqual(window.subtitle, subtitle)
        // Include both the window toolbar and the page header above the content.
        XCTAssertGreaterThan(bodyHeight, 0)
        let height = window.frame.height - bodyHeight
        XCTAssertGreaterThan(height, 0)
        return CGSize(width: window.frame.width, height: height)
    }
}
