import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class PythonPackageRequirementsViewTests: XCTestCase {
    private var snapshot: PythonPackageSnapshot {
        PythonPackageSnapshot(environmentID: UUID(), packages: [.init(name: "request_lib", version: "2.3")])
    }

    func testCountMatchesPhysicalLinesIncludingCommentsAndBlanks() async {
        for (text, expected) in [("", 0), ("\u{FEFF}", 0), ("\r\n", 1), ("\r\r\n\n", 3),
                                 ("\u{FEFF}\n# ignore\r\n\nA==1\rB==2", 5), ("a\u{2028}b\r", 1),
                                 (String(repeating: "\r\n", count: 10_001), 10_001)] {
            let count = await PythonRequirementsDraft.lines(in: text)
            XCTAssertEqual(count, expected)
        }
        let oversized = String(repeating: "x", count: PythonPackageRequirements.byteLimit + 1)
        let count = await PythonRequirementsDraft.lines(in: oversized)
        XCTAssertNil(count)
    }

    func testEditedCancelledOrClosedDraftRejectsStaleCheckAndFailure() async throws {
        let current = snapshot
        var draft = PythonRequirementsDraft()
        draft.edit("old==1")
        draft.begin()
        let oldID = try XCTUnwrap(draft.checkID)
        let old = try await PythonPackageRequirements.check(draft.input, against: current, revision: oldID)
        draft.edit("request-lib==2.3")
        draft.begin()
        let currentID = try XCTUnwrap(draft.checkID)
        let fresh = try await PythonPackageRequirements.check(draft.input, against: current, revision: currentID)
        draft.accept(old, against: current)
        draft.fail("旧错误", id: oldID)
        draft.accept(fresh, against: snapshot)
        XCTAssertEqual(draft.checkID, currentID)
        XCTAssertNil(draft.report)
        XCTAssertNil(draft.error)
        draft.accept(fresh, against: current)
        XCTAssertEqual(draft.report?.count(.same), 1)
        XCTAssertNil(draft.checkID)
        draft.cancel()
        XCTAssertEqual(draft.input, "request-lib==2.3")
        draft.begin()
        let cancelled = try XCTUnwrap(draft.checkID)
        draft.cancel()
        draft.fail("取消后到达", id: cancelled)
        draft.accept(fresh, against: current)
        XCTAssertNil(draft.error)
        XCTAssertNil(draft.report)
        draft = PythonRequirementsDraft()
        draft.accept(fresh, against: current)
        XCTAssertNil(draft.report)
        XCTAssertTrue(draft.input.isEmpty)
    }

    func testCommentOnlyInputRemainsEditable() async throws {
        let current = snapshot
        var draft = PythonRequirementsDraft()
        draft.edit("\r\n # 测试\r\n\r\n")
        draft.begin()
        let id = try XCTUnwrap(draft.checkID)
        let result = try await PythonPackageRequirements.check(draft.input, against: current, revision: id)
        draft.accept(result, against: current)
        XCTAssertNil(draft.report)
        XCTAssertNil(draft.checkID)
        XCTAssertTrue(draft.error?.contains("空行或注释") == true)
        draft.edit("request-lib==2.3")
        XCTAssertNil(draft.error)
    }

    func testSearchAndFilterRestartFromFirstPageWithoutDroppingEachOther() {
        var request = PythonRequirementsSearch()
        request.index = 2
        request.query = "test-"
        XCTAssertEqual(request.index, 0)
        request.index = 1
        request.filter = .different
        XCTAssertEqual(request.index, 0)
        XCTAssertEqual(request.query, "test-")
        request.index = 1
        request.query = ""
        XCTAssertEqual(request.index, 0)
        XCTAssertEqual(request.filter, .different)
        XCTAssertTrue(request.filtered)
    }

    func testAccessibilityIncludesBothVersionsAndBoundsConflictDetails() async throws {
        let multiple = (0..<200).map { "long-name==\($0).0" }.joined(separator: "\n")
        let input = "request-lib==2.1\n" + multiple
        let result = try await PythonPackageRequirements.check(input, against: snapshot, revision: UUID())
        let page = try await result.page(0, filter: .all, query: "")
        let mismatch = PythonRequirementDescription(try XCTUnwrap(page.rows.first { $0.kind == .different }))
        XCTAssertTrue(mismatch.label.contains("清单 request-lib == 2.1"))
        XCTAssertTrue(mismatch.label.contains("环境 request_lib == 2.3"))
        let conflict = PythonRequirementDescription(try XCTUnwrap(page.rows.first { $0.kind == .conflict }))
        XCTAssertTrue(conflict.label.contains("200 行"))
        XCTAssertTrue(conflict.label.contains("已截断"))
        XCTAssertLessThan(conflict.label.count, 1200)
        XCTAssertLessThan(try XCTUnwrap(conflict.required).count, 1040)
    }

    func testNarrowSheetFitsWithLongEnvironmentName() throws {
        let suite = "PythonRequirementsViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = PythonPackageRequirementsView(snapshot: snapshot, environmentName: String(repeating: "很长的环境名称", count: 40))
        let host = NSHostingView(rootView: view.defaultAppStorage(defaults))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 540)
        XCTAssertEqual(host.fittingSize.height, 460)
    }
}
