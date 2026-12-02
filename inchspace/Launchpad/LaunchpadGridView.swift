//
//  LaunchpadGridView.swift
//  inchspace
//
//  自适应分页网格、实时插入重排、中心悬停成组和边缘翻页。
//

import AppKit
import SwiftUI

struct LaunchpadGridView: View {
    let category: LaunchItemCategory
    @ObservedObject var repository: LaunchpadRepository
    @ObservedObject var dragCoordinator: LaunchpadDragCoordinator
    @Binding var openedGroupID: UUID?
    let onOpenItem: (LaunchItem) -> Void
    let onRenameItem: (LaunchItem) -> Void
    let onRenameGroup: (LaunchGroup) -> Void
    let onAddItem: () -> Void
    let onEditWebsite: (LaunchItem) -> Void
    let onError: (Error) -> Void

    @State private var cellFrames = LaunchpadFrameStore()
    @State private var dragSlots: LaunchpadDragSlotSnapshot?
    @State private var showsInsertionGap = false
    @State private var lastScrollTurn = Date.distantPast
    @State private var groupPendingDissolution: LaunchGroup?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let metrics = LaunchpadGridMetrics(size: proxy.size, layout: repository.library.layout)
            gridContent(metrics: metrics)
                .task(id: metrics.capacity) {
                    repository.normalize(category: category, capacity: metrics.capacity)
                }
        }
        .coordinateSpace(name: "launchpad-grid")
        .onChange(of: repository.library.layout) { _, _ in
            dragSlots = nil
            cellFrames = LaunchpadFrameStore()
            showsInsertionGap = false
        }
        .onDisappear {
            if dragCoordinator.state.phase != .idle {
                repository.cancelInteractiveMutation()
                dragCoordinator.reset()
            }
            dragSlots = nil
            showsInsertionGap = false
        }
        .confirmationDialog(
            groupPendingDissolution.map { "解散“\($0.name)”？" } ?? "解散程序组？",
            isPresented: Binding(
                get: { groupPendingDissolution != nil },
                set: { if !$0 { groupPendingDissolution = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("解散程序组，保留里面的程序") {
                guard let group = groupPendingDissolution else { return }
                performGroupDissolution(group.id, capacity: repository.library.layout.capacity)
                groupPendingDissolution = nil
            }
            Button("取消", role: .cancel) {
                groupPendingDissolution = nil
            }
        } message: {
            Text("组内程序会按当前顺序回到启动台，程序本身不会被删除。")
        }
    }

    @ViewBuilder
    private func gridContent(metrics: LaunchpadGridMetrics) -> some View {
        let pages = repository.pages(in: category, capacity: metrics.capacity)
        let currentPage = repository.selectedPage(for: category, capacity: metrics.capacity)
        let entries = pages[safe: currentPage]?.entries ?? []
        let displayedEntries = compactedEntries(entries)
        let availableGroups = repository.groups(in: category)

        VStack(spacing: 8) {
            ZStack {
                if entries.isEmpty {
                    emptyAreaInteractionSurface

                    VStack(spacing: 0) {
                        AppIconTile(symbol: category.librarySymbol, size: 72)
                        Text("还没有收藏的\(category.title)")
                            .font(.title3.weight(.semibold))
                            .padding(.top, 12)
                        Text(category.emptyDescription)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 6)
                        Button(category.addTitle, systemImage: "plus", action: onAddItem)
                            .buttonStyle(.glassProminent)
                            .controlSize(.large)
                            .keyboardShortcut("n", modifiers: .command)
                            .padding(.top, 18)
                    }
                    .multilineTextAlignment(.center)
                    .padding(18)
                } else {
                    GeometryReader { viewport in
                        ScrollView(.vertical) {
                            LazyVGrid(
                                columns: metrics.gridItems,
                                alignment: .leading,
                                spacing: metrics.verticalSpacing
                            ) {
                                ForEach(displayedEntries) { entry in
                                    entryCell(
                                        entry,
                                        availableGroups: availableGroups,
                                        metrics: metrics,
                                        pageIndex: currentPage
                                    )
                                        .frame(height: metrics.cellHeight)
                                }
                            }
                            .padding(.horizontal, metrics.horizontalPadding)
                            .frame(width: metrics.contentWidth, alignment: .leading)
                            .padding(.top, 12)
                            .frame(minHeight: viewport.size.height, alignment: .topLeading)
                            .background { emptyAreaInteractionSurface }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .id("\(category.rawValue)-\(currentPage)")
                    .transition(.opacity)
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 0.16),
                        value: displayedEntries.map(\.id)
                    )
                }

                if let draggedID = dragCoordinator.state.draggedEntryID,
                   let draggedEntry = entry(withID: draggedID) {
                    LaunchpadPositionedFloatingPreview(
                        entry: draggedEntry,
                        groupItems: groupItems(for: draggedEntry),
                        isGroupCandidate: dragCoordinator.state.isFolderMergeReady,
                        dragPosition: dragCoordinator.dragPosition,
                        scale: metrics.cellScale
                    )
                    .allowsHitTesting(false)
                    .zIndex(20)
                }
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button(category.addTitle, systemImage: "plus", action: onAddItem)
            }
            .background {
                ScrollWheelMonitor { direction in
                    guard !metrics.requiresScrolling,
                          !dragCoordinator.state.isDragging,
                          dragCoordinator.state.phase != .pressing,
                          Date().timeIntervalSince(lastScrollTurn) > 0.45 else { return }
                    lastScrollTurn = Date()
                    turnPage(direction: direction, metrics: metrics, carriesDraggedEntry: false)
                }
            }

            if !entries.isEmpty {
                HStack(spacing: 8) {
                    if dragCoordinator.state.isEditing {
                        Button("完成整理", systemImage: "checkmark", action: exitEditing)
                            .buttonStyle(.glass)
                            .disabled(dragCoordinator.state.isDragging)
                    } else {
                        Label("长按图标整理", systemImage: "hand.tap")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if pages.count > 1 {
                        LaunchpadPageIndicator(
                            pageCount: pages.count,
                            currentPage: currentPage,
                            selectPage: { page in
                                guard !dragCoordinator.state.isDragging else { return }
                                dragCoordinator.cancelPress()
                                withPageAnimation {
                                    repository.setSelectedPage(page, for: category, capacity: metrics.capacity)
                                }
                            },
                            moveBackward: { turnPage(direction: -1, metrics: metrics, carriesDraggedEntry: false) },
                            moveForward: { turnPage(direction: 1, metrics: metrics, carriesDraggedEntry: false) }
                        )
                    }
                }
                .frame(height: 28)
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
            }
        }
    }

    // Keep blank-area taps inside the scroll content. The enclosing container
    // owns the context menu so the grid cannot cover its interaction surface.
    private var emptyAreaInteractionSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(perform: exitEditing)
    }

    /// Keep the dragged cell alive so its gesture continues receiving events.
    /// Away from the grid its invisible placeholder moves to the end, closing
    /// the source gap. Over the grid it stays at the proposed model position,
    /// opening an insertion gap and pushing following icons backward.
    private func compactedEntries(_ entries: [LaunchEntry]) -> [LaunchEntry] {
        guard !showsInsertionGap else { return entries }
        guard let draggedID = dragCoordinator.state.draggedEntryID,
              let draggedIndex = entries.firstIndex(where: { $0.id == draggedID }),
              draggedIndex != entries.index(before: entries.endIndex) else { return entries }

        var result = entries
        result.append(result.remove(at: draggedIndex))
        return result
    }

    private func entryCell(
        _ entry: LaunchEntry,
        availableGroups: [LaunchGroup],
        metrics: LaunchpadGridMetrics,
        pageIndex: Int
    ) -> some View {
        let isDragged = dragCoordinator.state.draggedEntryID == entry.id
        let isCandidate = dragCoordinator.state.isFolderMergeReady
            && dragCoordinator.state.folderMergeTargetID == entry.id

        return LaunchpadEntryCell(
            entry: entry,
            groupItems: groupItems(for: entry),
            availableGroups: availableGroups,
            isDragged: isDragged,
            isGroupCandidate: isCandidate,
            isEditing: dragCoordinator.state.isEditing,
            onOpen: { open(entry) },
            onRename: { rename(entry) },
            onMoveToGroup: { groupID in
                repository.moveItem(entry.id, toGroup: groupID, category: category, capacity: metrics.capacity)
            },
            onDelete: { removeShortcut(entry.id, capacity: metrics.capacity) },
            onReveal: { reveal(entry) },
            onEditWebsite: {
                if case let .item(item) = entry { onEditWebsite(item) }
            },
            onDissolveGroup: {
                requestGroupDissolution(entry.id)
            }
        )
        .frame(width: 112, height: 112)
        .scaleEffect(metrics.cellScale, anchor: .topLeading)
        .frame(width: metrics.cellWidth, height: metrics.cellHeight, alignment: .topLeading)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("launchpad-grid"))
        } action: { frame in
            cellFrames[entry.id] = frame
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("launchpad-grid"))
                .onChanged { value in
                    handlePointerChanged(entry: entry, value: value, metrics: metrics, pageIndex: pageIndex)
                }
                .onEnded { _ in
                    handlePointerEnded(entry: entry, metrics: metrics)
                }
        )
    }

    private func handlePointerChanged(
        entry: LaunchEntry,
        value: DragGesture.Value,
        metrics: LaunchpadGridMetrics,
        pageIndex: Int
    ) {
        guard !pointerStartsOnRemoveControl(entry: entry, value: value) else { return }

        if dragCoordinator.state.phase == .idle {
            dragCoordinator.beginPress(entryID: entry.id, location: value.startLocation)
            return
        }

        if dragCoordinator.state.phase == .pressing {
            guard dragCoordinator.state.pressedEntryID == entry.id else { return }
            dragCoordinator.updatePress(entryID: entry.id, location: value.location)
            return
        }

        if dragCoordinator.state.phase == .editing {
            let distance = hypot(
                value.location.x - value.startLocation.x,
                value.location.y - value.startLocation.y
            )
            guard distance > LaunchpadInteractionConstants.dragStartDistance else { return }
            repository.beginInteractiveMutation()
            let flatIndex = repository.rootEntries(in: category).firstIndex { $0.id == entry.id } ?? 0
            dragSlots = makeDragSlots(pageIndex: pageIndex, capacity: metrics.capacity)
            let dragCenterOffset: CGSize
            if let sourceFrame = cellFrames[entry.id] {
                dragCenterOffset = CGSize(
                    width: sourceFrame.midX - value.startLocation.x,
                    height: sourceFrame.minY
                        + LaunchpadInteractionConstants.rootIconSize * metrics.cellScale / 2
                        - value.startLocation.y
                )
            } else {
                dragCenterOffset = .zero
            }
            dragCoordinator.beginDrag(
                entryID: entry.id,
                pageIndex: pageIndex,
                proposedIndex: flatIndex,
                dragCenterOffset: dragCenterOffset
            )
        }
        guard dragCoordinator.state.draggedEntryID == entry.id else { return }

        let dragCenter = dragCoordinator.dragCenter(for: value.location)
        handleDragChanged(location: dragCenter, metrics: metrics)
    }

    private func pointerStartsOnRemoveControl(
        entry: LaunchEntry,
        value: DragGesture.Value
    ) -> Bool {
        guard dragCoordinator.state.isEditing,
              dragCoordinator.state.draggedEntryID != entry.id,
              case .item = entry,
              let cellFrame = cellFrames[entry.id] else { return false }
        let scale = cellFrame.width / 112
        let unscaledFrame = CGRect(x: 0, y: 0, width: 112, height: 112)
        let localPoint = CGPoint(x: (value.startLocation.x - cellFrame.minX) / scale,
                                 y: (value.startLocation.y - cellFrame.minY) / scale)
        return LaunchpadRemoveControlLayout.hitFrame(in: unscaledFrame, iconSize: 68)
            .insetBy(dx: -2, dy: -2)
            .contains(localPoint)
    }

    private func handlePointerEnded(entry: LaunchEntry, metrics: LaunchpadGridMetrics) {
        if dragCoordinator.state.draggedEntryID == entry.id {
            finishDrag(metrics: metrics)
        } else {
            let endedTrackedPress = dragCoordinator.state.pressedEntryID == entry.id
            if dragCoordinator.finishPress(entryID: entry.id) {
                open(entry)
            } else if !endedTrackedPress,
                      dragCoordinator.state.phase == .editing,
                      case .group = entry {
                open(entry)
            }
        }
    }

    private func handleDragChanged(location: CGPoint, metrics: LaunchpadGridMetrics) {
        guard dragCoordinator.state.isDragging else { return }

        let currentPage = repository.selectedPage(for: category, capacity: metrics.capacity)
        if dragSlots?.pageIndex != currentPage {
            dragSlots = makeDragSlots(pageIndex: currentPage, capacity: metrics.capacity)
        }
        guard let slots = dragSlots else {
            showsInsertionGap = false
            dragCoordinator.updatePointer(location, pageIndex: currentPage)
            return
        }

        dragCoordinator.updatePointer(location, pageIndex: currentPage)
        showsInsertionGap = isNearReorderSlot(location, slots: slots)
        let centerCandidate = folderCandidate(
            at: location,
            slots: slots
        )

        dragCoordinator.hoverOver(candidateID: centerCandidate, location: location)

        // A candidate owns the interaction from the first frame in the merge
        // zone. The hover delay confirms the drop; it must not delay the
        // reorder lock or the destination will move before it can spring-load.
        if showsInsertionGap,
           dragCoordinator.state.folderMergeTargetID == nil,
           let proposedIndex = proposedFlatIndex(
               at: location,
               slots: slots,
               pageIndex: currentPage,
               capacity: metrics.capacity
           ),
           proposedIndex != dragCoordinator.state.proposedIndex,
           let draggedID = dragCoordinator.state.draggedEntryID {
            repository.moveRootEntry(
                id: draggedID,
                toFlatIndex: proposedIndex,
                category: category,
                capacity: metrics.capacity
            )
            dragCoordinator.updateProposedIndex(proposedIndex, pageIndex: currentPage)
        }

        let edgeDirection: Int?
        if location.x < metrics.edgePagingWidth {
            edgeDirection = -1
        } else if location.x > metrics.size.width - metrics.edgePagingWidth {
            edgeDirection = 1
        } else {
            edgeDirection = nil
        }
        dragCoordinator.scheduleEdgeTurn(direction: edgeDirection) { direction in
            turnPage(direction: direction, metrics: metrics, carriesDraggedEntry: true)
        }
    }

    private func isNearReorderSlot(
        _ location: CGPoint,
        slots: LaunchpadDragSlotSnapshot
    ) -> Bool {
        let proximity: CGFloat = 12
        return slots.frames.contains {
            $0.insetBy(dx: -proximity, dy: -proximity).contains(location)
        }
    }

    private func folderCandidate(
        at location: CGPoint,
        slots: LaunchpadDragSlotSnapshot
    ) -> UUID? {
        guard category == .application,
              let draggedID = dragCoordinator.state.draggedEntryID,
              let draggedItem = repository.item(withID: draggedID),
              draggedItem.category == .application,
              draggedItem.groupID == nil else { return nil }

        if let lockedID = dragCoordinator.state.folderMergeTargetID,
           let lockedIndex = slots.entryIDs.firstIndex(of: lockedID),
           slots.frames.indices.contains(lockedIndex) {
            let lockedFrame = cellFrames[lockedID] ?? slots.frames[lockedIndex]
            let exitFrame = LaunchpadLayoutEngine.folderActivationFrame(
                in: lockedFrame,
                iconSize: LaunchpadInteractionConstants.rootIconSize,
                activationFraction: LaunchpadInteractionConstants.folderMergeZoneScale,
                expansion: LaunchpadInteractionConstants.folderExitTolerance
            )
            if exitFrame.contains(location) { return lockedID }
        }

        for (index, targetID) in slots.entryIDs.enumerated() where targetID != draggedID {
            guard let target = entry(withID: targetID), isValidFolderTarget(target) else { continue }
            let currentFrame = cellFrames[targetID] ?? slots.frames[index]
            let activationFrame = LaunchpadLayoutEngine.folderActivationFrame(
                in: currentFrame,
                iconSize: LaunchpadInteractionConstants.rootIconSize,
                activationFraction: LaunchpadInteractionConstants.folderMergeZoneScale
            )
            if activationFrame.contains(location) { return targetID }
        }
        return nil
    }

    private func isValidFolderTarget(_ entry: LaunchEntry) -> Bool {
        switch entry {
        case let .item(item):
            return item.category == .application && item.groupID == nil
        case let .group(group):
            return group.category == .application
        }
    }

    private func proposedFlatIndex(
        at location: CGPoint,
        slots: LaunchpadDragSlotSnapshot,
        pageIndex: Int,
        capacity: Int
    ) -> Int? {
        let currentLocalIndex = dragCoordinator.state.proposedIndex.map { $0 - pageIndex * capacity }
        guard let localIndex = LaunchpadLayoutEngine.proposedSlotIndex(
            at: location,
            in: slots.frames,
            currentIndex: currentLocalIndex,
            hysteresis: LaunchpadInteractionConstants.reorderHysteresis,
            commitFraction: LaunchpadInteractionConstants.reorderCommitFraction
        ) else { return nil }
        let lastIndex = max(repository.rootEntries(in: category).count - 1, 0)
        return min(pageIndex * capacity + localIndex, lastIndex)
    }

    private func finishDrag(metrics: LaunchpadGridMetrics) {
        guard let draggedID = dragCoordinator.state.draggedEntryID else { return }
        do {
            if let groupTarget = dragCoordinator.committedGroupTarget {
                try repository.completeGroupDrop(
                    draggedID: draggedID,
                    targetID: groupTarget,
                    category: category,
                    capacity: metrics.capacity
                )
            } else if !showsInsertionGap {
                let lastIndex = max(repository.rootEntries(in: category).count - 1, 0)
                repository.moveRootEntry(
                    id: draggedID,
                    toFlatIndex: lastIndex,
                    category: category,
                    capacity: metrics.capacity
                )
            }
            repository.commitInteractiveMutation(category: category, capacity: metrics.capacity)
        } catch {
            repository.cancelInteractiveMutation()
            onError(error)
        }
        dragSlots = nil
        showsInsertionGap = false
        dragCoordinator.finishDrag()
    }

    private func turnPage(direction: Int, metrics: LaunchpadGridMetrics, carriesDraggedEntry: Bool) {
        if !carriesDraggedEntry {
            guard !dragCoordinator.state.isDragging else { return }
            dragCoordinator.cancelPress()
        }
        let pages = repository.pages(in: category, capacity: metrics.capacity)
        let current = repository.selectedPage(for: category, capacity: metrics.capacity)
        let destination = min(max(current + direction, 0), max(pages.count - 1, 0))
        guard destination != current else { return }

        dragSlots = nil
        withPageAnimation {
            repository.setSelectedPage(destination, for: category, capacity: metrics.capacity)
            if carriesDraggedEntry, let draggedID = dragCoordinator.state.draggedEntryID {
                let rootCount = repository.rootEntries(in: category).count
                let destinationIndex = direction > 0
                    ? min(destination * metrics.capacity, rootCount - 1)
                    : min((destination + 1) * metrics.capacity - 1, rootCount - 1)
                repository.moveRootEntry(
                    id: draggedID,
                    toFlatIndex: max(destinationIndex, 0),
                    category: category,
                    capacity: metrics.capacity
                )
                dragCoordinator.updateProposedIndex(max(destinationIndex, 0), pageIndex: destination)
            }
        }
    }

    private func makeDragSlots(pageIndex: Int, capacity: Int) -> LaunchpadDragSlotSnapshot? {
        let entries = repository.pages(in: category, capacity: capacity)[safe: pageIndex]?.entries ?? []
        let frames = entries.compactMap { cellFrames[$0.id] }
        guard !frames.isEmpty, frames.count == entries.count else { return nil }
        return LaunchpadDragSlotSnapshot(
            pageIndex: pageIndex,
            entryIDs: entries.map(\.id),
            frames: frames
        )
    }

    private func exitEditing() {
        guard dragCoordinator.state.phase != .idle else { return }
        repository.cancelInteractiveMutation()
        dragSlots = nil
        showsInsertionGap = false
        dragCoordinator.reset()
    }

    private func withPageAnimation(_ changes: () -> Void) {
        if reduceMotion {
            changes()
        } else {
            withAnimation(.easeInOut(duration: 0.22), changes)
        }
    }

    private func entry(withID id: UUID) -> LaunchEntry? {
        if let item = repository.item(withID: id), item.groupID == nil { return .item(item) }
        if let group = repository.group(withID: id) { return .group(group) }
        return nil
    }

    private func groupItems(for entry: LaunchEntry) -> [LaunchItem] {
        if case let .group(group) = entry { return repository.items(in: group.id) }
        return []
    }

    private func open(_ entry: LaunchEntry) {
        switch entry {
        case let .item(item): onOpenItem(item)
        case let .group(group): openedGroupID = group.id
        }
    }

    private func rename(_ entry: LaunchEntry) {
        switch entry {
        case let .item(item): onRenameItem(item)
        case let .group(group): onRenameGroup(group)
        }
    }

    private func removeShortcut(_ itemID: UUID, capacity: Int) {
        dragCoordinator.cancelPress()
        withRemovalAnimation {
            repository.deleteItem(itemID, capacity: capacity)
        }
    }

    private func requestGroupDissolution(_ groupID: UUID) {
        dragCoordinator.cancelPress()
        groupPendingDissolution = repository.group(withID: groupID)
    }

    private func performGroupDissolution(_ groupID: UUID, capacity: Int) {
        withRemovalAnimation {
            repository.dissolveGroup(groupID, capacity: capacity)
        }
    }

    private func withRemovalAnimation(_ changes: () -> Void) {
        if reduceMotion {
            changes()
        } else {
            withAnimation(.easeOut(duration: 0.16), changes)
        }
    }

    private func reveal(_ entry: LaunchEntry) {
        guard case let .item(item) = entry else { return }
        do { try LaunchpadOpenService.revealInFinder(item) } catch { onError(error) }
    }

}

struct LaunchpadGridMetrics {
    static let columnCount = 6
    static let minimumSpacing: CGFloat = 12
    static let minimumWidth: CGFloat = 28 * 2 + 112 * CGFloat(columnCount)
        + minimumSpacing * CGFloat(columnCount - 1)
    let size: CGSize
    let columns: Int
    let rows: Int
    let capacity: Int
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let cellScale: CGFloat
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat
    let horizontalPadding: CGFloat
    let edgePagingWidth: CGFloat = 32

    init(size: CGSize, layout: LaunchpadLayoutPreferences = LaunchpadLayoutPreferences()) {
        self.size = size
        columns = layout.columns
        rows = layout.rows
        capacity = layout.capacity
        let width = max(size.width, 1)
        let height = max(size.height - 58, 1)
        horizontalPadding = min(28, max(0, (width - 112 * CGFloat(columns)) / 2))
        let usableWidth = width - horizontalPadding * 2
        cellScale = min(1, usableWidth / (112 * CGFloat(columns)))
        cellWidth = 112 * cellScale
        cellHeight = 112 * cellScale
        horizontalSpacing = max(0, (usableWidth - CGFloat(columns) * cellWidth) / CGFloat(columns - 1))
        verticalSpacing = min(18, max(0, (height - CGFloat(rows) * cellHeight) / CGFloat(rows - 1)))
    }

    var contentWidth: CGFloat {
        CGFloat(columns) * cellWidth + CGFloat(columns - 1) * horizontalSpacing + horizontalPadding * 2
    }

    var contentHeight: CGFloat {
        CGFloat(rows) * cellHeight + CGFloat(rows - 1) * verticalSpacing
    }

    var requiresScrolling: Bool {
        contentWidth > size.width + 0.001 || contentHeight > size.height - 58 + 0.001
    }

    var gridItems: [GridItem] {
        Array(
            repeating: GridItem(.fixed(cellWidth), spacing: horizontalSpacing, alignment: .top),
            count: columns
        )
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// Layout measurement cache used by drag hit-testing. It intentionally does not
/// publish mutations, because frame changes must not invalidate the layout that
/// produced them.
@MainActor
final class LaunchpadFrameStore {
    private var frames: [UUID: CGRect] = [:]

    subscript(id: UUID) -> CGRect? {
        get { frames[id] }
        set { frames[id] = newValue }
    }
}

struct LaunchpadDragSlotSnapshot {
    let pageIndex: Int
    let entryIDs: [UUID]
    let frames: [CGRect]
}

struct LaunchpadPageIndicator: View {
    let pageCount: Int
    let currentPage: Int
    let selectPage: (Int) -> Void
    let moveBackward: () -> Void
    let moveForward: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Button(action: moveBackward) {
                Image(systemName: "chevron.left")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一页")
            .disabled(currentPage <= 0)
            .keyboardShortcut(.leftArrow, modifiers: [.command])

            Menu {
                Picker("页码", selection: Binding(get: { currentPage }, set: selectPage)) {
                    ForEach(0..<pageCount, id: \.self) { page in
                        Text("第 \(page + 1) 页").tag(page)
                    }
                }
            } label: {
                Text("\(currentPage + 1) / \(pageCount)")
                    .font(.caption.monospacedDigit().weight(.medium))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("第 \(currentPage + 1) 页，共 \(pageCount) 页")
            .help("跳转到指定页")

            Button(action: moveForward) {
                Image(systemName: "chevron.right")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("下一页")
            .disabled(currentPage + 1 >= pageCount)
            .keyboardShortcut(.rightArrow, modifiers: [.command])
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 5)
        .background(Color.secondary.opacity(0.07), in: Capsule())
    }
}

/// 仅监听位于网格范围内的横向触控板/滚轮事件，不参与命中测试。
private struct ScrollWheelMonitor: NSViewRepresentable {
    let onTurn: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTurn: onTurn) }

    func makeNSView(context: Context) -> PassiveEventView {
        let view = PassiveEventView()
        context.coordinator.view = view
        context.coordinator.start()
        return view
    }

    func updateNSView(_ nsView: PassiveEventView, context: Context) {
        context.coordinator.onTurn = onTurn
    }

    static func dismantleNSView(_ nsView: PassiveEventView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        weak var view: NSView?
        var onTurn: (Int) -> Void
        private var monitor: Any?

        init(onTurn: @escaping (Int) -> Void) { self.onTurn = onTurn }

        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let view, event.window == view.window else { return event }
                let point = view.convert(event.locationInWindow, from: nil)
                guard view.bounds.contains(point) else { return event }
                let horizontal = event.scrollingDeltaX
                let shiftedVertical = event.modifierFlags.contains(.shift) ? event.scrollingDeltaY : 0
                let delta = abs(horizontal) >= abs(shiftedVertical) ? horizontal : shiftedVertical
                if abs(delta) > 8 { self.onTurn(delta > 0 ? -1 : 1) }
                return event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { stop() }
    }

    final class PassiveEventView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
