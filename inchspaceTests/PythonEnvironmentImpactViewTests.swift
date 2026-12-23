import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor final class PythonEnvironmentImpactViewTests: XCTestCase {
    private let a = PythonEnvironment(name: "Web", path: "/fixture/a", workingDirectory: "/fixture")
    private let b = PythonEnvironment(name: "web", path: "/fixture/b", workingDirectory: "/fixture")

    private func impact(tasks: Bool = true, projects: Bool = true, starting: Bool = false) throws -> PythonEnvironmentImpact {
        let task = RunnerTask(name: "构建", command: "private-arguments", workingDirectoryPath: "/fixture",
                              launchMode: .temporary, environment: [], pythonEnvironmentID: b.id)
        let ref = ProjectReference(kind: .task, objectID: task.id)
        let project = WorkspaceProject(name: "项目", resources: [.init(kind: .python, objectID: a.id), ref], startup: [ref])
        return try XCTUnwrap(PythonEnvironmentImpact(ids: [a.id, b.id], environments: [a, b], tasks: tasks ? [task] : nil,
                                                     projects: projects ? [project] : nil, launching: starting ? project.id : nil))
    }

    func testReviewRejectsChangedSelectionOrPartialVisibilityWithoutReinterpretingContextMenu() throws {
        let impact = try impact()
        let request = PythonEnvironmentReview(impact: impact, purpose: .remove, fromContextMenu: false)
        let menu = PythonEnvironmentReview(impact: impact, purpose: .remove, fromContextMenu: true)
        let unrelated = UUID()
        let all = impact.ids.union([unrelated])
        XCTAssertTrue(request.matches(selection: impact.ids, visible: all))
        XCTAssertFalse(request.matches(selection: [a.id], visible: all))
        XCTAssertFalse(request.matches(selection: all, visible: all))
        XCTAssertTrue(menu.matches(selection: [unrelated], visible: all))
        for review in [menu, request] {
            XCTAssertFalse(review.matches(selection: impact.ids, visible: [b.id, unrelated]))
            XCTAssertTrue(review.canConfirm(acknowledged: false))
            XCTAssertEqual(review.summary, "2 个环境 · 绑定 1 个任务 · 关联 1 个项目")
            XCTAssertTrue(review.projectSummary.contains("直接关联 1 个项目，经任务关联 1 个"))
        }
    }

    func testReadOnlyAndLaunchingScopesCannotRemoveEvenWithAcknowledgement() throws {
        let readOnly = PythonEnvironmentReview(impact: try impact(), purpose: .inspect, fromContextMenu: true)
        let blocked = PythonEnvironmentReview(impact: try impact(starting: true), purpose: .remove, fromContextMenu: false)
        for item in [readOnly, blocked] {
            XCTAssertFalse(item.canConfirm(acknowledged: false))
            XCTAssertFalse(item.canConfirm(acknowledged: true))
        }
    }

    func testMissingCatalogDoesNotPresentAZeroCountOrGrantImplicitConsent() throws {
        for input in [try impact(tasks: false), try impact(projects: false), try impact(tasks: false, projects: false)] {
            let review = PythonEnvironmentReview(impact: input, purpose: .remove, fromContextMenu: false)
            XCTAssertTrue(review.summary.contains("关联项目总数未知"))
            XCTAssertEqual(review.summary.contains("绑定任务未知"), input.tasksUnknown)
            XCTAssertFalse(review.summary.contains("0 个"))
            if !input.projectsUnknown { XCTAssertTrue(review.projectSummary.contains("直接关联 1 个项目")) }
            XCTAssertFalse(review.canConfirm(acknowledged: false))
            XCTAssertTrue(review.canConfirm(acknowledged: true))
        }
    }

    func testCompactSheetKeepsRowsScrollableAndFooterVisible() throws {
        for input in [try impact(), try impact(tasks: false), try impact(starting: true)] {
            let review = PythonEnvironmentReview(impact: input, purpose: .remove, fromContextMenu: false)
            let host = NSHostingView(rootView: PythonEnvironmentImpactView(review: review, close: {}, confirm: { _ in XCTFail() }))
            host.frame = .init(x: 0, y: 0, width: 540, height: 460)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 540, accuracy: 1)
            XCTAssertEqual(host.fittingSize.height, 460, accuracy: 1)
            func scroll(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap { scroll(in: $0) }.first
            }
            let rows = try XCTUnwrap(scroll(in: host))
            XCTAssertGreaterThan(rows.bounds.height, 90)
            XCTAssertLessThanOrEqual(rows.convert(rows.bounds, to: host).maxY, 420)
        }
    }
}
