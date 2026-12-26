//
//  LaunchpadLayoutEngineTests.swift
//  inchspaceTests
//

import AppKit
import Combine
import CoreGraphics
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class LaunchpadLayoutEngineTests: XCTestCase {
    func testWorkbenchMinimumWidthDoesNotDisplaceSidebar() {
        let fileURL = temporaryLibraryURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let repository = LaunchpadRepository(
            persistence: LaunchpadPersistenceService(fileURL: fileURL)
        )
        let host = NSHostingView(rootView: WorkbenchView(repository: repository)
            .environmentObject(AppVisibilityController.shared))

        // A 900-point window must also accommodate the widest sidebar and its divider.
        let availableDetailWidth: CGFloat = 900 - 280 - 1
        XCTAssertLessThanOrEqual(host.fittingSize.width, availableDetailWidth)
        for width in [availableDetailWidth, 676, 1000] {
            host.frame = CGRect(x: 0, y: 0, width: width, height: 560)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.frame.width, width, accuracy: 0.001)
        }
    }

    func testWindowWidthOnlyChangesGridSpacing() {
        let narrow = LaunchpadGridMetrics(size: CGSize(width: LaunchpadGridMetrics.minimumWidth, height: 600))
        let wide = LaunchpadGridMetrics(size: CGSize(width: 1200, height: 600))

        XCTAssertEqual(narrow.columns, 6)
        XCTAssertEqual(wide.columns, narrow.columns)
        XCTAssertEqual(wide.cellWidth, narrow.cellWidth)
        XCTAssertEqual(wide.capacity, narrow.capacity)
        XCTAssertEqual(narrow.horizontalSpacing, LaunchpadGridMetrics.minimumSpacing)
        XCTAssertGreaterThan(wide.horizontalSpacing, narrow.horizontalSpacing)
        for metrics in [narrow, wide] {
            let contentWidth = CGFloat(metrics.columns) * metrics.cellWidth
                + CGFloat(metrics.columns - 1) * metrics.horizontalSpacing
                + metrics.horizontalPadding * 2
            XCTAssertEqual(contentWidth, metrics.size.width, accuracy: 0.001)
        }
    }

    func testNarrowGridPreservesConfiguredRowsColumnsAndCapacity() {
        for rows in LaunchpadLayoutPreferences.rowRange {
            for columns in LaunchpadLayoutPreferences.columnRange {
                let layout = LaunchpadLayoutPreferences(rows: rows, columns: columns)
                for width: CGFloat in [400, 571, 628, 740, 788, 1000] {
                    for height: CGFloat in [300, 600, 900] {
                        let metrics = LaunchpadGridMetrics(size: CGSize(width: width, height: height), layout: layout)
                        XCTAssertEqual(metrics.columns, columns)
                        XCTAssertEqual(metrics.rows, rows)
                        XCTAssertEqual(metrics.capacity, rows * columns)
                        XCTAssertGreaterThanOrEqual(metrics.horizontalSpacing, 0)
                        let contentWidth = CGFloat(columns) * metrics.cellWidth
                            + CGFloat(columns - 1) * metrics.horizontalSpacing
                            + metrics.horizontalPadding * 2
                        XCTAssertGreaterThan(metrics.cellScale, 0)
                        XCTAssertLessThanOrEqual(metrics.cellScale, 1)
                        XCTAssertEqual(metrics.cellWidth, 112 * metrics.cellScale)
                        XCTAssertEqual(metrics.cellHeight, metrics.cellWidth)
                        XCTAssertEqual(contentWidth, width, accuracy: 0.001)
                        let contentHeight = CGFloat(rows) * metrics.cellHeight
                            + CGFloat(rows - 1) * metrics.verticalSpacing
                        XCTAssertGreaterThanOrEqual(contentHeight, CGFloat(rows) * metrics.cellHeight)
                        XCTAssertEqual(metrics.contentWidth, contentWidth)
                        XCTAssertEqual(metrics.contentHeight, contentHeight)
                        XCTAssertEqual(metrics.requiresScrolling,
                                       contentWidth > width + 0.001 || contentHeight > height - 58 + 0.001)
                    }
                }
            }
        }
    }

    func testIconScaleDependsOnColumnsButNotWindowHeight() {
        let fewerColumns = LaunchpadGridMetrics(
            size: CGSize(width: 620, height: 600),
            layout: LaunchpadLayoutPreferences(columns: 4)
        )
        let moreColumns = LaunchpadGridMetrics(
            size: CGSize(width: 620, height: 600),
            layout: LaunchpadLayoutPreferences(columns: 8)
        )
        let shorterWindow = LaunchpadGridMetrics(
            size: CGSize(width: 620, height: 300),
            layout: LaunchpadLayoutPreferences(columns: 8)
        )

        XCTAssertEqual(fewerColumns.cellScale, 1)
        XCTAssertLessThan(moreColumns.cellScale, fewerColumns.cellScale)
        XCTAssertEqual(shorterWindow.cellScale, moreColumns.cellScale)
        XCTAssertEqual(shorterWindow.contentWidth, 620, accuracy: 0.001)
        XCTAssertTrue(shorterWindow.requiresScrolling)
    }

    func testLayoutDefaultsValidationAndPersistence() throws {
        let legacy = try JSONDecoder().decode(LaunchpadLibrary.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.layout, LaunchpadLayoutPreferences(rows: 4, columns: 6))
        let invalid = try JSONDecoder().decode(LaunchpadLayoutPreferences.self,
            from: Data("{\"rows\":-1,\"columns\":999}".utf8))
        XCTAssertEqual(invalid.rows, 2)
        XCTAssertEqual(invalid.columns, 8)
        let fileURL = temporaryLibraryURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let persistence = LaunchpadPersistenceService(fileURL: fileURL)
        let repository = LaunchpadRepository(persistence: persistence)
        repository.setLayout(rows: 3, columns: 5)
        repository.saveImmediately()
        XCTAssertEqual(try persistence.load()?.layout, LaunchpadLayoutPreferences(rows: 3, columns: 5))
    }

    func testChangingLayoutRepaginatesWithoutLosingOrder() throws {
        let (repository, _) = try makeRepository(itemCount: 40)
        let original = repository.rootEntries(in: .application).map(\.id)
        repository.setSelectedPage(1, for: .application, capacity: 24)
        repository.setLayout(rows: 2, columns: 3)
        XCTAssertEqual(repository.rootEntries(in: .application).map(\.id), original)
        XCTAssertEqual(repository.pages(in: .application, capacity: 6).count, 7)
        repository.setLayout(rows: 6, columns: 8)
        XCTAssertEqual(repository.rootEntries(in: .application).map(\.id), original)
        XCTAssertEqual(repository.selectedPage(for: .application, capacity: 48), 0)
    }

    func testGridAlwaysReservesConfiguredColumnsForLeadingAlignment() {
        for columns in LaunchpadLayoutPreferences.columnRange {
            for width: CGFloat in [400, 1000] {
                let metrics = LaunchpadGridMetrics(
                    size: CGSize(width: width, height: 600),
                    layout: LaunchpadLayoutPreferences(columns: columns)
                )
                XCTAssertEqual(metrics.gridItems.count, columns)
            }
        }
    }

    func testDragCenterKeepsInitialGrabOffsetAfterDragBegins() async throws {
        let coordinator = LaunchpadDragCoordinator(longPressDuration: 0.01)
        let entryID = UUID()
        coordinator.beginPress(entryID: entryID, location: .zero)
        try await waitUntil { coordinator.state.phase == .editing }
        coordinator.beginDrag(
            entryID: entryID,
            pageIndex: 0,
            proposedIndex: 0,
            dragCenterOffset: CGSize(width: 12, height: -7)
        )

        XCTAssertEqual(
            coordinator.dragCenter(for: CGPoint(x: 100, y: 80)),
            CGPoint(x: 112, y: 73)
        )
        coordinator.updatePointer(CGPoint(x: 112, y: 73), pageIndex: 0)
        XCTAssertEqual(coordinator.dragPosition.location, CGPoint(x: 112, y: 73))
    }

    func testMoveForwardUsesInsertionInsteadOfSwap() {
        XCTAssertEqual(
            LaunchpadLayoutEngine.moving([0, 1, 2, 3], value: 3, to: 1),
            [0, 3, 1, 2]
        )
    }

    func testMoveBackwardUsesInsertionInsteadOfSwap() {
        XCTAssertEqual(
            LaunchpadLayoutEngine.moving([0, 1, 2, 3], value: 0, to: 3),
            [1, 2, 3, 0]
        )
    }

    func testMovingClampsDestinationAndSkipsUnchangedIndex() {
        XCTAssertEqual(LaunchpadLayoutEngine.moving([0, 1, 2], value: 0, to: 99), [1, 2, 0])
        XCTAssertEqual(LaunchpadLayoutEngine.moving([0, 1, 2], value: 2, to: -99), [2, 0, 1])
        XCTAssertEqual(LaunchpadLayoutEngine.moving([0, 1, 2], value: 1, to: 1), [0, 1, 2])
    }

    func testEmptySlotsAndDegenerateLayoutParameters() {
        XCTAssertEqual(LaunchpadLayoutEngine.moving([], value: 1, to: 0), [])
        XCTAssertEqual(LaunchpadLayoutEngine.moving([1], value: 1, to: .max), [1])
        XCTAssertEqual(LaunchpadLayoutEngine.pages(from: [1, 2], capacity: 0), [[1], [2]])
        XCTAssertNil(LaunchpadLayoutEngine.proposedSlotIndex(at: .zero, in: [], currentIndex: 0, hysteresis: -1))
        let slots = [CGRect(x: -10, y: -10, width: 20, height: 20), CGRect(x: 90, y: -10, width: 20, height: 20)]
        XCTAssertEqual(LaunchpadLayoutEngine.proposedSlotIndex(at: CGPoint(x: 51, y: 0), in: slots,
                                                              currentIndex: 0, hysteresis: -20), 1)
        XCTAssertEqual(LaunchpadLayoutEngine.proposedSlotIndex(at: CGPoint(x: 55, y: 0), in: slots,
                                                              currentIndex: 0, hysteresis: 10, commitFraction: 0.1), 0)
    }

    func testStableSlotHysteresisPreventsBoundaryOscillation() {
        let slots = [
            CGRect(x: -20, y: -20, width: 40, height: 40),
            CGRect(x: 80, y: -20, width: 40, height: 40),
        ]

        XCTAssertEqual(
            LaunchpadLayoutEngine.proposedSlotIndex(
                at: CGPoint(x: 55, y: 0),
                in: slots,
                currentIndex: 0,
                hysteresis: 10
            ),
            0
        )
        XCTAssertEqual(
            LaunchpadLayoutEngine.proposedSlotIndex(
                at: CGPoint(x: 61, y: 0),
                in: slots,
                currentIndex: 0,
                hysteresis: 10
            ),
            1
        )
        XCTAssertEqual(
            LaunchpadLayoutEngine.proposedSlotIndex(
                at: CGPoint(x: 45, y: 0),
                in: slots,
                currentIndex: 1,
                hysteresis: 10
            ),
            1
        )
        XCTAssertEqual(
            LaunchpadLayoutEngine.proposedSlotIndex(
                at: CGPoint(x: 39, y: 0),
                in: slots,
                currentIndex: 1,
                hysteresis: 10
            ),
            0
        )
    }

    func testFolderAwareReorderWaitsUntilPointerPassesTargetCenter() {
        let slots = [
            CGRect(x: -20, y: -20, width: 40, height: 40),
            CGRect(x: 80, y: -20, width: 40, height: 40),
        ]

        XCTAssertEqual(
            LaunchpadLayoutEngine.proposedSlotIndex(
                at: CGPoint(x: 100, y: 0),
                in: slots,
                currentIndex: 0,
                hysteresis: 10,
                commitFraction: 1
            ),
            0
        )
        XCTAssertEqual(
            LaunchpadLayoutEngine.proposedSlotIndex(
                at: CGPoint(x: 111, y: 0),
                in: slots,
                currentIndex: 0,
                hysteresis: 10,
                commitFraction: 1
            ),
            1
        )
    }

    func testFolderActivationFrameUsesOnlyIconCenter() {
        let cell = CGRect(x: 20, y: 40, width: 112, height: 112)
        let activation = LaunchpadLayoutEngine.folderActivationFrame(
            in: cell,
            iconSize: 68,
            activationFraction: 0.60
        )

        XCTAssertEqual(activation.width, 40.8, accuracy: 0.001)
        XCTAssertEqual(activation.height, 40.8, accuracy: 0.001)
        XCTAssertEqual(activation.midX, cell.midX, accuracy: 0.001)
        XCTAssertLessThan(activation.maxY, cell.minY + 68)
        XCTAssertFalse(activation.contains(CGPoint(x: cell.midX, y: cell.maxY - 8)))
    }

    func testShortPressDoesNotEnterEditing() {
        let coordinator = LaunchpadDragCoordinator()
        let id = UUID()
        coordinator.beginPress(entryID: id, location: .zero)

        XCTAssertEqual(coordinator.state.phase, .pressing)
        XCTAssertTrue(coordinator.finishPress(entryID: id))
        XCTAssertEqual(coordinator.state.phase, .idle)

        coordinator.beginDrag(
            entryID: id,
            pageIndex: 0,
            proposedIndex: 0
        )
        XCTAssertEqual(coordinator.state.phase, .idle)
    }

    func testMovementCancelsLongPress() async throws {
        let coordinator = LaunchpadDragCoordinator()
        let id = UUID()
        coordinator.beginPress(entryID: id, location: .zero)
        coordinator.updatePress(
            entryID: id,
            location: CGPoint(x: LaunchpadInteractionConstants.longPressMovementTolerance + 1, y: 0)
        )

        try await Task.sleep(for: .seconds(LaunchpadInteractionConstants.longPressDuration + 0.1))
        XCTAssertEqual(coordinator.state.phase, .pressing)
        XCTAssertFalse(coordinator.state.isLongPressEligible)
        XCTAssertFalse(coordinator.finishPress(entryID: id))
        XCTAssertEqual(coordinator.state.phase, .idle)
    }

    func testLongPressEntersEditingAndSuppressesOpen() async throws {
        let coordinator = LaunchpadDragCoordinator()
        let id = UUID()
        coordinator.beginPress(entryID: id, location: .zero)

        try await waitUntil { coordinator.state.phase == .editing }
        XCTAssertEqual(coordinator.state.phase, .editing)
        XCTAssertFalse(coordinator.finishPress(entryID: id))
        XCTAssertEqual(coordinator.state.phase, .editing)

        coordinator.beginDrag(
            entryID: id,
            pageIndex: 0,
            proposedIndex: 0
        )
        XCTAssertEqual(coordinator.state.phase, .dragging)
        coordinator.finishDrag()
        XCTAssertEqual(coordinator.state.phase, .editing)
        coordinator.reset()
        XCTAssertEqual(coordinator.state.phase, .idle)
    }

    func testHoverBeforeDelayDoesNotArmFolder() async throws {
        let (coordinator, _, targetID) = try await makeDraggingCoordinator(folderHoverDelay: 0.5)
        coordinator.hoverOver(candidateID: targetID, location: .zero)

        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(coordinator.state.phase, .hoveringForFolder)
        XCTAssertNil(coordinator.committedGroupTarget)
    }

    func testReleasedDragCannotTriggerPendingEdgeTurn() async throws {
        let (coordinator, _, _) = try await makeDraggingCoordinator(folderHoverDelay: 0.02)
        coordinator.scheduleEdgeTurn(direction: 1) { _ in XCTFail("Released drag turned a page") }
        coordinator.finishDrag()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(coordinator.state.phase, .editing)
    }

    func testHoverArmsFolderThenLeavingCancelsIt() async throws {
        let (coordinator, _, targetID) = try await makeDraggingCoordinator(folderHoverDelay: 0.02)
        coordinator.hoverOver(candidateID: targetID, location: .zero)

        try await waitUntil { coordinator.state.phase == .folderReady }
        XCTAssertEqual(coordinator.state.phase, .folderReady)
        XCTAssertEqual(coordinator.committedGroupTarget, targetID)

        coordinator.hoverOver(candidateID: nil, location: CGPoint(x: 100, y: 100))
        XCTAssertEqual(coordinator.state.phase, .dragging)
        XCTAssertNil(coordinator.state.folderMergeTargetID)
        XCTAssertNil(coordinator.committedGroupTarget)
    }

    func testHoverMovementBeyondToleranceRestartsDelay() async throws {
        let (coordinator, _, targetID) = try await makeDraggingCoordinator(folderHoverDelay: 0.5)
        coordinator.hoverOver(candidateID: targetID, location: .zero)
        try await Task.sleep(for: .milliseconds(20))

        let movedLocation = CGPoint(
            x: LaunchpadInteractionConstants.folderMovementTolerance + 1,
            y: 0
        )
        coordinator.hoverOver(candidateID: targetID, location: movedLocation)
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(coordinator.state.phase, .hoveringForFolder)
        XCTAssertEqual(coordinator.state.folderHoverStartLocation, movedLocation)
        XCTAssertNil(coordinator.committedGroupTarget)
    }

    func testMoveAcrossPagesInBothDirections() {
        let values = Array(0..<8)
        let movedToSecondPage = LaunchpadLayoutEngine.moving(values, value: 1, to: 6)
        XCTAssertEqual(LaunchpadLayoutEngine.pages(from: movedToSecondPage, capacity: 4), [[0, 2, 3, 4], [5, 6, 1, 7]])

        let movedToFirstPage = LaunchpadLayoutEngine.moving(movedToSecondPage, value: 7, to: 1)
        XCTAssertEqual(LaunchpadLayoutEngine.pages(from: movedToFirstPage, capacity: 4), [[0, 7, 2, 3], [4, 5, 6, 1]])
    }

    func testCreateAndJoinGroup() throws {
        let (repository, _) = try makeRepository(itemCount: 4)
        let items = repository.rootEntries(in: .application).compactMap { entry -> LaunchItem? in
            if case let .item(item) = entry { return item }
            return nil
        }
        let originalOrder = items.map(\.id)
        try repository.completeGroupDrop(
            draggedID: items[0].id,
            targetID: items[1].id,
            category: .application,
            capacity: 4
        )

        let group = try XCTUnwrap(repository.groups(in: .application).first)
        XCTAssertEqual(group.name, "应用组")
        XCTAssertEqual(group.itemIDs, [items[1].id, items[0].id])
        XCTAssertEqual(repository.rootEntries(in: .application).count, 3)
        XCTAssertEqual(
            repository.rootEntries(in: .application).map(\.id),
            [group.id] + Array(originalOrder.dropFirst(2))
        )

        try repository.completeGroupDrop(
            draggedID: items[2].id,
            targetID: group.id,
            category: .application,
            capacity: 4
        )
        XCTAssertEqual(repository.group(withID: group.id)?.itemIDs, [items[1].id, items[0].id, items[2].id])
    }

    func testMovingOutDissolvesSingleItemGroupAutomatically() throws {
        let (repository, _) = try makeRepository(itemCount: 3)
        let ids = repository.rootEntries(in: .application).map(\.id)
        try repository.completeGroupDrop(
            draggedID: ids[0],
            targetID: ids[1],
            category: .application,
            capacity: 4
        )
        let groupID = try XCTUnwrap(repository.groups(in: .application).first?.id)

        repository.moveItemOutOfGroup(ids[0], insertAt: 0, capacity: 4)
        XCTAssertNil(repository.item(withID: ids[0])?.groupID)
        XCTAssertNil(repository.group(withID: groupID))
        XCTAssertNil(repository.item(withID: ids[1])?.groupID)
        XCTAssertEqual(repository.rootEntries(in: .application).map(\.id), [ids[0], ids[1], ids[2]])
    }

    func testDissolvingGroupKeepsMembersInGroupOrder() throws {
        let (repository, _) = try makeRepository(itemCount: 4)
        let ids = repository.rootEntries(in: .application).map(\.id)
        try repository.completeGroupDrop(
            draggedID: ids[0],
            targetID: ids[1],
            category: .application,
            capacity: 4
        )
        let groupID = try XCTUnwrap(repository.groups(in: .application).first?.id)
        try repository.completeGroupDrop(
            draggedID: ids[2],
            targetID: groupID,
            category: .application,
            capacity: 4
        )

        repository.dissolveGroup(groupID, capacity: 4)

        XCTAssertNil(repository.group(withID: groupID))
        XCTAssertEqual(repository.rootEntries(in: .application).map(\.id), [ids[1], ids[0], ids[2], ids[3]])
        XCTAssertTrue(repository.library.items.allSatisfy { $0.groupID == nil })
    }

    func testInvalidGroupingOperationsDoNotChangeData() throws {
        let (repository, _) = try makeRepository(itemCount: 4)
        let ids = repository.rootEntries(in: .application).map(\.id)
        let original = repository.library

        XCTAssertThrowsError(
            try repository.completeGroupDrop(
                draggedID: ids[0],
                targetID: ids[0],
                category: .application,
                capacity: 4
            )
        )
        XCTAssertEqual(repository.library, original)

        try repository.completeGroupDrop(
            draggedID: ids[0],
            targetID: ids[1],
            category: .application,
            capacity: 4
        )
        let group = try XCTUnwrap(repository.groups(in: .application).first)
        let grouped = repository.library
        XCTAssertThrowsError(
            try repository.completeGroupDrop(
                draggedID: group.id,
                targetID: ids[2],
                category: .application,
                capacity: 4
            )
        )
        XCTAssertEqual(repository.library, grouped)
    }

    func testSameApplicationCannotJoinGroupTwice() throws {
        let (repository, _) = try makeRepository(itemCount: 3)
        let ids = repository.rootEntries(in: .application).map(\.id)
        try repository.completeGroupDrop(
            draggedID: ids[0],
            targetID: ids[1],
            category: .application,
            capacity: 4
        )
        let groupID = try XCTUnwrap(repository.groups(in: .application).first?.id)
        try repository.completeGroupDrop(
            draggedID: ids[2],
            targetID: groupID,
            category: .application,
            capacity: 4
        )
        let grouped = repository.library

        XCTAssertThrowsError(
            try repository.completeGroupDrop(
                draggedID: ids[2],
                targetID: groupID,
                category: .application,
                capacity: 4
            )
        )
        XCTAssertEqual(repository.library, grouped)
    }

    func testWebsitesCannotCreateProgramGroups() throws {
        let websites = makeItems(count: 2, category: .website)
        let (repository, _) = try makeRepository(library: LaunchpadLibrary(items: websites))

        XCTAssertThrowsError(
            try repository.completeGroupDrop(
                draggedID: websites[0].id,
                targetID: websites[1].id,
                category: .website,
                capacity: 4
            )
        )
        XCTAssertTrue(repository.groups(in: .website).isEmpty)
        XCTAssertEqual(repository.rootEntries(in: .website).map(\.id), websites.map(\.id))
    }

    func testDeleteCompactsPagesAndRemovesEmptyPage() throws {
        let (repository, _) = try makeRepository(itemCount: 5)
        XCTAssertEqual(repository.pages(in: .application, capacity: 4).count, 2)
        let id = repository.rootEntries(in: .application).first!.id
        repository.deleteItem(id, capacity: 4)
        XCTAssertEqual(repository.pages(in: .application, capacity: 4).count, 1)
        XCTAssertEqual(repository.rootEntries(in: .application).count, 4)
    }

    func testDeletingGroupedItemDissolvesSingleItemGroupAndPreservesRemainingShortcut() throws {
        let (repository, persistence) = try makeRepository(itemCount: 3)
        let ids = repository.rootEntries(in: .application).map(\.id)
        try repository.completeGroupDrop(
            draggedID: ids[0],
            targetID: ids[1],
            category: .application,
            capacity: 4
        )
        let groupID = try XCTUnwrap(repository.groups(in: .application).first?.id)

        repository.deleteItem(ids[0], capacity: 4)

        XCTAssertNil(repository.item(withID: ids[0]))
        XCTAssertNil(repository.group(withID: groupID))
        XCTAssertNil(repository.item(withID: ids[1])?.groupID)
        XCTAssertEqual(Set(repository.rootEntries(in: .application).map(\.id)), Set([ids[1], ids[2]]))

        repository.saveImmediately()
        let restored = LaunchpadRepository(persistence: persistence)
        XCTAssertNil(restored.item(withID: ids[0]))
        XCTAssertNotNil(restored.item(withID: ids[1]))
        XCTAssertNil(restored.group(withID: groupID))
    }

    func testDeletingGroupedItemCompactsRemainingGroupOrder() throws {
        let (repository, _) = try makeRepository(itemCount: 4)
        let ids = repository.rootEntries(in: .application).map(\.id)
        try repository.completeGroupDrop(
            draggedID: ids[0],
            targetID: ids[1],
            category: .application,
            capacity: 4
        )
        let groupID = try XCTUnwrap(repository.groups(in: .application).first?.id)
        try repository.completeGroupDrop(
            draggedID: ids[2],
            targetID: groupID,
            category: .application,
            capacity: 4
        )

        repository.deleteItem(ids[1], capacity: 4)

        let remainingItems = repository.items(in: groupID)
        XCTAssertEqual(remainingItems.map(\.id), [ids[0], ids[2]])
        XCTAssertEqual(remainingItems.map(\.orderIndex), [0, 1])
    }

    func testKeyboardCanEnterAndExitEditingWithoutHoldingPointer() {
        let coordinator = LaunchpadDragCoordinator()
        XCTAssertTrue(coordinator.state.allowsAdding)
        coordinator.enterEditing()
        XCTAssertTrue(coordinator.state.isEditing)
        XCTAssertFalse(coordinator.state.allowsAdding)
        XCTAssertFalse(coordinator.state.isDragging)
        coordinator.reset()
        XCTAssertEqual(coordinator.state.phase, .idle)
        XCTAssertTrue(coordinator.state.allowsAdding)
    }

    func testAllEditingPhasesDisableAddingWithoutChangingDragCapability() {
        let editingPhases: [LaunchDragState.Phase] = [.editing, .dragging, .hoveringForFolder, .folderReady, .edgePaging]
        for phase in editingPhases {
            var state = LaunchDragState()
            state.phase = phase
            XCTAssertTrue(state.isEditing)
            XCTAssertFalse(state.allowsAdding)
        }
        for phase in [LaunchDragState.Phase.idle, .pressing] {
            var state = LaunchDragState()
            state.phase = phase
            XCTAssertTrue(state.allowsAdding)
        }
    }

    func testCancelRestoresOriginalSnapshot() throws {
        let (repository, _) = try makeRepository(itemCount: 4)
        let original = repository.rootEntries(in: .application).map(\.id)
        repository.beginInteractiveMutation()
        repository.moveRootEntry(id: original[0], toFlatIndex: 3, category: .application, capacity: 4)
        XCTAssertNotEqual(repository.rootEntries(in: .application).map(\.id), original)
        repository.cancelInteractiveMutation()
        XCTAssertEqual(repository.rootEntries(in: .application).map(\.id), original)
    }

    func testCategoriesKeepIndependentOrdersAndPages() throws {
        let appItems = makeItems(count: 3, category: .application)
        let websites = makeItems(count: 3, category: .website)
        let (repository, _) = try makeRepository(library: LaunchpadLibrary(items: appItems + websites))
        let originalWebsites = repository.rootEntries(in: .website).map(\.id)
        repository.moveRootEntry(id: appItems[0].id, toFlatIndex: 2, category: .application, capacity: 2)
        repository.setSelectedPage(1, for: .application, capacity: 2)

        XCTAssertEqual(repository.rootEntries(in: .website).map(\.id), originalWebsites)
        XCTAssertEqual(repository.selectedPage(for: .website, capacity: 2), 0)
        XCTAssertEqual(repository.selectedPage(for: .application, capacity: 2), 1)
    }

    func testPersistenceRestoresLayoutAndGroups() throws {
        let (repository, persistence) = try makeRepository(itemCount: 4)
        let ids = repository.rootEntries(in: .application).map(\.id)
        try repository.completeGroupDrop(
            draggedID: ids[0],
            targetID: ids[1],
            category: .application,
            capacity: 4
        )
        repository.saveImmediately()

        let restored = LaunchpadRepository(persistence: persistence)
        XCTAssertEqual(restored.library, repository.library)
    }

    func testMissingLibraryStartsWithNoDefaultIcons() {
        let repository = LaunchpadRepository(
            persistence: LaunchpadPersistenceService(fileURL: temporaryLibraryURL())
        )

        XCTAssertTrue(repository.library.items.isEmpty)
        XCTAssertTrue(repository.library.groups.isEmpty)
        XCTAssertNil(repository.persistenceError)
    }

    func testNewLaunchpadLibraryUsesPrivatePermissionsEvenAfterReplacement() throws {
        let file = temporaryLibraryURL()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let persistence = LaunchpadPersistenceService(fileURL: file)
        try persistence.save(LaunchpadLibrary())
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try persistence.save(LaunchpadLibrary())
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
    }

    func testUnreadableLibraryShowsEmptyLaunchpadInsteadOfDefaultIcons() throws {
        let fileURL = temporaryLibraryURL()
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not valid launchpad data".utf8).write(to: fileURL)

        let repository = LaunchpadRepository(
            persistence: LaunchpadPersistenceService(fileURL: fileURL)
        )

        XCTAssertTrue(repository.library.items.isEmpty)
        XCTAssertTrue(repository.library.groups.isEmpty)
        XCTAssertNotNil(repository.persistenceError)
        XCTAssertThrowsError(try repository.add(makeItem(index: 0, category: .application), capacity: 12))
        repository.saveImmediately()
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("not valid launchpad data".utf8))
    }

    func testFutureLibraryIsNotSilentlyDowngraded() throws {
        let future = LaunchpadLibrary(version: LaunchpadLibrary.currentVersion + 1,
                                      items: [makeItem(index: 1, category: .website)])
        let (repository, persistence) = try makeRepository(library: future)
        XCTAssertNotNil(repository.persistenceError)
        XCTAssertThrowsError(try repository.configurationSnapshot())
        repository.saveImmediately()
        XCTAssertEqual(try persistence.load(), future)
    }

    func testUnknownObjectsAndNullItemsAreNotMigratedIntoEmptyLibraries() throws {
        let file = temporaryLibraryURL()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let persistence = LaunchpadPersistenceService(fileURL: file)
        for json in [#"{"entries":["saved"]}"#, #"{"version":1,"shortcuts":[1]}"#, #"{"items":null}"#] {
            let original = Data(json.utf8)
            try original.write(to: file)
            let repository = LaunchpadRepository(persistence: persistence)
            XCTAssertNotNil(repository.persistenceError, json)
            XCTAssertThrowsError(try repository.configurationSnapshot(), json)
            repository.saveImmediately()
            XCTAssertEqual(try Data(contentsOf: file), original, json)
        }
        for json in ["{}", #"{"items":[]}"#] {
            try Data(json.utf8).write(to: file)
            let repository = LaunchpadRepository(persistence: persistence)
            XCTAssertNil(repository.persistenceError, json)
            XCTAssertEqual(try repository.configurationSnapshot(), LaunchpadLibrary(), json)
            XCTAssertEqual(try persistence.load(), LaunchpadLibrary(), json)
        }
    }

    func testRepairReportsDuplicatesAndPreservesCaseSensitivePathsAndQueries() throws {
        let urls = ["https://example.org/Doc", "https://EXAMPLE.ORG/Doc/", "https://example.org/doc",
                    "https://example.org/?id=A", "https://example.org/?id=a"]
        let items = urls.map { LaunchItem(name: $0, category: .website, target: .website(url: $0)) }
        let (repository, persistence) = try makeRepository(library: LaunchpadLibrary(items: items))
        XCTAssertEqual(repository.removedDuplicateCount, 1)
        XCTAssertEqual(repository.library.items, [items[0], items[2], items[3], items[4]])
        XCTAssertEqual(try persistence.load(), repository.library)
        XCTAssertEqual(LaunchpadRepository(persistence: persistence).removedDuplicateCount, 0)
    }

    func testPreviouslyPersistedDefaultIconsMigrateToEmptyLibrary() throws {
        let legacyApplications = [
            ("Safari", "com.apple.Safari"),
            ("备忘录", "com.apple.Notes"),
            ("日历", "com.apple.iCal"),
            ("文本编辑", "com.apple.TextEdit"),
            ("预览", "com.apple.Preview"),
            ("系统设置", "com.apple.systempreferences"),
            ("App Store", "com.apple.AppStore"),
        ]
        let items = legacyApplications.enumerated().map { index, application in
            LaunchItem(
                name: application.0,
                category: .application,
                target: .application(bundleIdentifier: application.1, path: nil),
                orderIndex: index
            )
        }
        let fileURL = temporaryLibraryURL()
        let persistence = LaunchpadPersistenceService(fileURL: fileURL)
        try persistence.save(LaunchpadLibrary(items: items))

        let repository = LaunchpadRepository(persistence: persistence)

        XCTAssertTrue(repository.library.items.isEmpty)
        XCTAssertTrue(try XCTUnwrap(persistence.load()).items.isEmpty)
    }

    func testLegacyFlatItemArrayStillLoads() throws {
        let legacyItem = makeItems(count: 1, category: .application)[0]
        let encodedItem = try JSONEncoder().encode(legacyItem)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedItem) as? [String: Any]
        )
        object.removeValue(forKey: "groupID")
        object["isFavorite"] = true
        object["lastOpenedAt"] = "2026-08-07T06:00:00Z"
        object.removeValue(forKey: "isAvailable")
        object.removeValue(forKey: "bookmarkData")
        let legacyData = try JSONSerialization.data(withJSONObject: [object])
        let fileURL = temporaryLibraryURL()
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try legacyData.write(to: fileURL)

        let restored = LaunchpadRepository(
            persistence: LaunchpadPersistenceService(fileURL: fileURL)
        )
        let item = try XCTUnwrap(restored.library.items.first)
        XCTAssertEqual(item.id, legacyItem.id)
        XCTAssertEqual(item.name, legacyItem.name)
        XCTAssertTrue(item.isAvailable)
        XCTAssertNil(item.groupID)
        XCTAssertEqual(restored.library.version, LaunchpadLibrary.currentVersion)
    }

    func testLegacyLibraryWithoutGroupsStillLoads() throws {
        let item = makeItems(count: 1, category: .application)[0]
        let encodedItem = try JSONEncoder().encode(item)
        let itemObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedItem) as? [String: Any]
        )
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "items": [itemObject],
        ])
        let fileURL = temporaryLibraryURL()
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL)

        let restored = LaunchpadRepository(
            persistence: LaunchpadPersistenceService(fileURL: fileURL)
        )
        XCTAssertEqual(restored.library.items.map(\.id), [item.id])
        XCTAssertTrue(restored.library.groups.isEmpty)
        XCTAssertTrue(restored.library.selectedPages.isEmpty)
    }

    func testDuplicateApplicationIsRejected() throws {
        let item = makeItems(count: 1, category: .application)[0]
        let (repository, _) = try makeRepository(library: LaunchpadLibrary(items: [item]))
        let duplicate = LaunchItem(
            name: "重复程序",
            category: .application,
            target: item.target
        )
        XCTAssertThrowsError(try repository.add(duplicate, capacity: 8))
    }

    func testWhitespaceNamesAreRejectedForShortcutsAndGroups() throws {
        let (repository, _) = try makeRepository(itemCount: 2)
        let items = repository.library.items
        try repository.completeGroupDrop(draggedID: items[0].id, targetID: items[1].id, category: .application, capacity: 6)
        let before = repository.library
        let groupID = try XCTUnwrap(before.groups.first?.id)
        let blank = " 　\t\n"
        XCTAssertNil(LaunchpadRepository.normalizedName(blank))
        repository.renameItem(id: items[0].id, to: blank)
        repository.renameGroup(id: groupID, to: blank)
        XCTAssertEqual(repository.library, before)
        repository.renameGroup(id: groupID, to: " 新分组 ")
        XCTAssertEqual(repository.group(withID: groupID)?.name, "新分组")
    }

    func testBatchPublishesOnceAndSkipsDuplicatesWithinAndAcrossSelections() throws {
        let (repository, persistence) = try makeRepository(itemCount: 2)
        let original = repository.library
        let additions = [2, 3, 4].map { makeItem(index: $0, category: .application) }
        let duplicates = [makeItem(index: 1, category: .application), makeItem(index: 2, category: .application)]
        var published = [LaunchpadLibrary]()
        let observation = repository.$library.dropFirst().sink { published.append($0) }
        defer { observation.cancel() }
        XCTAssertEqual(try repository.addBatch(additions + duplicates, capacity: 2), duplicates)
        XCTAssertEqual(published, [repository.library])
        XCTAssertEqual(repository.rootEntries(in: .application).map(\.id), (original.items + additions).map(\.id))
        XCTAssertEqual(repository.selectedPage(for: .application, capacity: 2), 1)
        XCTAssertEqual(try persistence.load(), original)
        repository.saveImmediately()
        XCTAssertEqual(try persistence.load(), repository.library)
    }

    func testNewItemIsAppendedToEndOfEachCategory() throws {
        for category in LaunchItemCategory.allCases {
            let existingItems = makeItems(count: 5, category: category)
            let (repository, _) = try makeRepository(
                library: LaunchpadLibrary(items: existingItems)
            )
            let newItem = makeItem(index: 99, category: category)

            try repository.add(newItem, capacity: 4)

            XCTAssertEqual(repository.rootEntries(in: category).map(\.id), existingItems.map(\.id) + [newItem.id])
            XCTAssertEqual(repository.pages(in: category, capacity: 4).last?.entries.last?.id, newItem.id)
        }
    }

    func testDuplicateIdentifierIsRejected() throws {
        let item = makeItems(count: 1, category: .application)[0]
        let (repository, _) = try makeRepository(library: LaunchpadLibrary(items: [item]))
        let duplicateID = LaunchItem(
            id: item.id,
            name: "不同网站",
            category: .website,
            target: .website(url: "https://example.org")
        )

        XCTAssertThrowsError(try repository.add(duplicateID, capacity: 8))
    }

    func testWebsiteIconCacheKeyIncludesExplicitIconAddress() {
        let target = LaunchTarget.website(url: "https://example.com")
        let first = LaunchItem(
            name: "示例",
            category: .website,
            target: target,
            iconReference: "https://example.com/first.png"
        )
        let second = LaunchItem(
            id: first.id,
            name: first.name,
            category: first.category,
            target: target,
            iconReference: "https://example.com/second.png"
        )

        XCTAssertNotEqual(first.iconCacheKey, second.iconCacheKey)
    }

    func testWebsiteMetadataParsesTitleAndPrefersLargestIcon() {
        let html = """
        <html><head>
          <title> Example &amp; Tools </title>
          <link rel="icon" sizes="32x32" href="/favicon-32.png">
          <link href='/touch.png' rel='apple-touch-icon' sizes='180x180'>
          <link rel="icon" type="image/svg+xml" href="icons/mark.svg">
          <link rel="icon" href="file:///tmp/local.png">
          <link rel="icon" href="https://user@example.org/private.png">
        </head></html>
        """

        let metadata = WebsiteMetadataService.parse(
            html: html,
            baseURL: URL(string: "https://example.com/path/page")!
        )

        XCTAssertEqual(metadata.title, "Example & Tools")
        XCTAssertEqual(metadata.iconURLs.map(\.absoluteString), [
            "https://example.com/path/icons/mark.svg",
            "https://example.com/touch.png",
            "https://example.com/favicon-32.png",
        ])
    }

    func testInvalidBookmarkAndWebsiteAreRejected() {
        XCTAssertThrowsError(try SecurityScopedBookmarkService.resolve(Data([0, 1, 2])))
        XCTAssertNil(LaunchpadOpenService.normalizedWebsiteURL(from: "://"))
        XCTAssertNil(LaunchpadOpenService.normalizedWebsiteURL(from: "ftp://example.com"))
        XCTAssertEqual(
            LaunchpadOpenService.normalizedWebsiteURL(from: "example.com")?.absoluteString,
            "https://example.com"
        )
        for invalid in ["http:/example.com", "mailto:user@example.com", "https://example.com/a b", "https://x/\nq",
                        "https://%20.com", "https://a..b", "http://-host", "https://[invalid]", "https://host:65536"] {
            XCTAssertNil(LaunchpadOpenService.normalizedWebsiteURL(from: invalid), invalid)
        }
        for valid in ["localhost:8080/path", "http://[::1]:8080", "中文.中国/文档", "example.com/a%20b?to=https://x"] {
            XCTAssertNotNil(LaunchpadOpenService.normalizedWebsiteURL(from: valid), valid)
        }
    }

    func testCancelledMetadataLookupCannotCommitWebsite() async throws {
        let (repository, _) = try makeRepository(itemCount: 0)
        let operation = Task {
            try await repository.saveWebsite(replacing: nil, name: "", address: "example.org", iconAddress: "") { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return nil // The metadata service converts URLSession cancellation into a missing page.
            }
        }
        do {
            try await operation.value
            XCTFail("A cancelled sheet committed its changes")
        } catch is CancellationError {}
        XCTAssertTrue(repository.library.items.isEmpty)
    }

    func testPendingWebsiteEditCannotOverwriteAReplacementWithTheSameID() async throws {
        let original = makeItem(index: 0, category: .website)
        let (repository, persistence) = try makeRepository(library: LaunchpadLibrary(items: [original]))
        defer { try? FileManager.default.removeItem(at: persistence.fileURL.deletingLastPathComponent()) }
        var renamed = original
        renamed.name = "导入的名称"
        var redirected = original
        redirected.target = .website(url: "https://replacement.test")
        var updatedIcon = original
        updatedIcon.iconReference = "https://example.com/new-icon.png"
        let directory = LaunchItem(id: original.id, name: original.name, category: .directory, target: .directory(path: "/tmp"))
        for replacement in [renamed, redirected, updatedIcon, directory] {
            try repository.replaceConfiguration(LaunchpadLibrary(items: [original]))
            let imported = LaunchpadLibrary(items: [replacement])
            do {
                try await repository.saveWebsite(replacing: original, name: "旧编辑", address: "edited.test", iconAddress: "") { _ in
                    do { try repository.replaceConfiguration(imported) }
                    catch { XCTFail(error.localizedDescription) }
                    return nil
                }
                XCTFail("旧网站编辑覆盖了新导入的入口")
            } catch LaunchpadRepository.RepositoryError.websiteChanged {}
            XCTAssertEqual(repository.library, imported)
            repository.saveImmediately()
            XCTAssertEqual(try persistence.load(), imported)
        }
    }

    func testWebsiteEditKeepsAnUnrelatedAvailabilityChange() async throws {
        let original = makeItem(index: 0, category: .website)
        let (repository, persistence) = try makeRepository(library: LaunchpadLibrary(items: [original]))
        defer { try? FileManager.default.removeItem(at: persistence.fileURL.deletingLastPathComponent()) }
        try await repository.saveWebsite(replacing: original, name: "新名称", address: "example.com/0", iconAddress: "") { _ in
            repository.markUnavailable(itemID: original.id)
            return nil
        }
        repository.saveImmediately()
        let saved = try XCTUnwrap(persistence.load()?.items.first)
        XCTAssertEqual(saved.name, "新名称")
        XCTAssertFalse(saved.isAvailable)
    }

    func testWebsiteDuplicateIsNamedBeforeLookupAndEditingSameItemIsAllowed() async throws {
        let (repository, _) = try makeRepository(itemCount: 0)
        try await repository.saveWebsite(replacing: nil, name: " 原名 ", address: "example.org", iconAddress: "") { _ in
            WebsiteMetadata(title: "网页标题", iconURLs: [])
        }
        let item = try XCTUnwrap(repository.library.items.first)
        XCTAssertEqual(item.name, "原名")
        do {
            try await repository.saveWebsite(replacing: nil, name: "", address: "https://EXAMPLE.ORG/", iconAddress: "") { _ in
                XCTFail("The duplicate should be detected locally")
                return nil
            }
            XCTFail("Added a duplicate website")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(item.name))
        }
        try await repository.saveWebsite(replacing: item, name: "新名", address: "example.org", iconAddress: "example.org/i.png") { _ in
            XCTFail("Explicit fields should not require a network request")
            return nil
        }
        XCTAssertEqual(repository.library.items.map(\.name), ["新名"])
        XCTAssertEqual(repository.item(withID: item.id)?.iconReference, "https://example.org/i.png")
    }

    func testWebsiteMetadataRecognizesGBKFromHeaderOrMarkup() {
        let title = Data("<title>".utf8) + Data([0xD6, 0xD0, 0xCE, 0xC4]) + Data("</title>".utf8)
        XCTAssertEqual(WebsiteMetadataService.decodeHTML(title, charset: "GBK"), "<title>中文</title>")
        let meta = "<meta charset='GB18030'>"
        XCTAssertEqual(WebsiteMetadataService.decodeHTML(Data(meta.utf8) + title, charset: nil), meta + "<title>中文</title>")
    }

    func testWebsiteRedirectsAreHTTPOnlyAndLimitedPerRequest() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.org"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
        let policy = WebsiteRedirectPolicy()
        let task = URLSession.shared.dataTask(with: url)
        defer { task.cancel() }
        for (target, allowed) in [(URL(filePath: "/tmp"), false), (url, true), (url, true), (url, true), (url, false)] {
            let followed = await withCheckedContinuation { continuation in
                policy.urlSession(.shared, task: task, willPerformHTTPRedirection: response,
                                  newRequest: URLRequest(url: target)) { received in
                    continuation.resume(returning: received != nil)
                }
            }
            XCTAssertEqual(followed, allowed)
        }
    }

    func testRapidMovesNeverDuplicateOrLoseEntries() throws {
        let (repository, _) = try makeRepository(itemCount: 40)
        let originalIDs = Set(repository.rootEntries(in: .application).map(\.id))
        for step in 0..<200 {
            let entries = repository.rootEntries(in: .application)
            let movingID = entries[step % entries.count].id
            repository.moveRootEntry(
                id: movingID,
                toFlatIndex: (step * 7) % entries.count,
                category: .application,
                capacity: 12
            )
        }
        let finalIDs = repository.rootEntries(in: .application).map(\.id)
        XCTAssertEqual(Set(finalIDs), originalIDs)
        XCTAssertEqual(finalIDs.count, Set(finalIDs).count)
    }

    func testThreeHundredItemsPaginateWithoutLoss() throws {
        let (repository, _) = try makeRepository(itemCount: 300)
        let pages = repository.pages(in: .application, capacity: 35)
        XCTAssertEqual(pages.count, 9)
        XCTAssertEqual(pages.flatMap(\.entries).count, 300)
        XCTAssertEqual(Set(pages.flatMap(\.entries).map(\.id)).count, 300)
    }

    private func makeRepository(itemCount: Int) throws -> (LaunchpadRepository, LaunchpadPersistenceService) {
        try makeRepository(library: LaunchpadLibrary(items: makeItems(count: itemCount, category: .application)))
    }

    private func makeRepository(
        library: LaunchpadLibrary
    ) throws -> (LaunchpadRepository, LaunchpadPersistenceService) {
        let fileURL = temporaryLibraryURL()
        let persistence = LaunchpadPersistenceService(fileURL: fileURL)
        try persistence.save(library)
        return (LaunchpadRepository(persistence: persistence), persistence)
    }

    private func temporaryLibraryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("inchspace-tests-\(UUID().uuidString)")
            .appendingPathComponent("library.json")
    }

    private func makeDraggingCoordinator(
        folderHoverDelay: TimeInterval
    ) async throws -> (LaunchpadDragCoordinator, UUID, UUID) {
        let coordinator = LaunchpadDragCoordinator(
            longPressDuration: 0.01,
            folderHoverDelay: folderHoverDelay
        )
        let sourceID = UUID()
        let targetID = UUID()
        coordinator.beginPress(entryID: sourceID, location: .zero)
        try await waitUntil { coordinator.state.phase == .editing }
        XCTAssertEqual(coordinator.state.phase, .editing)
        XCTAssertFalse(coordinator.finishPress(entryID: sourceID))
        coordinator.beginDrag(entryID: sourceID, pageIndex: 0, proposedIndex: 0)
        XCTAssertEqual(coordinator.state.phase, .dragging)
        return (coordinator, sourceID, targetID)
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition(), "Timed out waiting for asynchronous state change.")
    }

    private func makeItems(count: Int, category: LaunchItemCategory) -> [LaunchItem] {
        (0..<count).map { makeItem(index: $0, category: category) }
    }

    private func makeItem(index: Int, category: LaunchItemCategory) -> LaunchItem {
        let target: LaunchTarget
        switch category {
        case .application:
            target = .application(bundleIdentifier: "test.app.\(index)", path: nil)
        case .directory:
            target = .directory(path: "/tmp/test-directory-\(index)")
        case .website:
            target = .website(url: "https://example.com/\(index)")
        }
        return LaunchItem(
            name: "项目 \(index)",
            category: category,
            target: target,
            pageIndex: index / 4,
            orderIndex: index % 4
        )
    }
}
