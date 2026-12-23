import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class ConfigurationBackupComparisonViewTests: XCTestCase {
    func testChangingAnySearchConditionReturnsToFirstPage() {
        var request = BackupComparisonSearch()
        XCTAssertFalse(request.filtered)
        request.index = 4
        request.section = .library
        XCTAssertEqual(request.index, 0)
        request.index = 2
        request.filter = .changed
        XCTAssertEqual(request.index, 0)
        request.index = 1
        request.query = "入口"
        XCTAssertEqual(request.index, 0)
        XCTAssertTrue(request.filtered)
        request.query = ""
        XCTAssertEqual(request.section, .library)
        XCTAssertEqual(request.filter, .changed)
        XCTAssertTrue(request.filtered)
    }

    private func document(_ version: String, offset: TimeInterval = 0, hides: Bool = true) -> ConfigurationBackup {
        ConfigurationBackup(library: LaunchpadLibrary(), preferences: .init(hidesAfterOpen: hides, windowPosition: .screenCenter),
                            appVersion: version, exportedAt: Date(timeIntervalSince1970: 1_800_000_000 + offset))
    }

    func testOnlyDisplayMetadataAndSelectionNumbersDistinguishTies() {
        let a = ConfigurationBackupComparison.Snapshot(document(""))
        let b = ConfigurationBackupComparison.Snapshot(document("file:///private/example", offset: 0.1))
        let first = BackupComparisonSource(a, other: b, number: 1)
        let second = BackupComparisonSource(b, other: a, number: 2)
        XCTAssertEqual(first.title, second.title)
        XCTAssertFalse(second.title.contains("private"))
        XCTAssertTrue(first.detail.hasPrefix("第 1 份"))
        XCTAssertTrue(second.detail.hasPrefix("第 2 份"))
        let later = ConfigurationBackupComparison.Snapshot(document("", offset: 2))
        XCTAssertEqual(BackupComparisonSource(a, other: later, number: 1).detail, "启动台、通用设置")
    }

    func testClosingTheComparisonWindowDropsTheSnapshotsAndReport() async throws {
        let suite = "BackupComparisonViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = try document("1.0").encoded()
        let b = try document("1.0", hides: false).encoded()
        let model = ConfigurationBackupComparisonModel(reader: { $0.lastPathComponent == "a" ? a : b })
        func waitForModel() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while model.isBusy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.isBusy)
        }
        model.load(URL(fileURLWithPath: "/synthetic/a"), for: .a)
        try await waitForModel()
        model.load(URL(fileURLWithPath: "/synthetic/b"), for: .b)
        try await waitForModel()
        model.compare()
        try await waitForModel()
        XCTAssertEqual(model.report?.count(), 1)
        let view = ConfigurationBackupComparisonView(model: model).defaultAppStorage(defaults)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 560, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.height, 480)
        XCTAssertLessThanOrEqual(host.fittingSize.width, 560)
        let unrelated = NSWindow()
        unrelated.isReleasedWhenClosed = false
        unrelated.close()
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: window)
        XCTAssertNotNil(model.report)
        window.close()
        XCTAssertNil(model.report)
        XCTAssertNil(model.snapshot(.a))
        XCTAssertNil(model.snapshot(.b))
    }
}
