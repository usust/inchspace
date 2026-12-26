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
    var onRepair: ((LaunchItem) -> Void)? = nil
    let onRenameItem: (LaunchItem) -> Void
    let onRenameGroup: (LaunchGroup) -> Void
    let onAddItem: () -> Void
    let onEditWebsite: (LaunchItem) -> Void
    let onError: (Error) -> Void

    @State private var selection = Set<UUID>()
    @State private var anchor: UUID?
    @State private var removal: [LaunchEntry] = []
    @StateObject private var batch = AppBatchOperation<UUID>()
    @State private var cellFrames = LaunchpadFrameStore()
    @State private var dragSlots: LaunchpadDragSlotSnapshot?
    @State private var showsInsertionGap = false
    @State private var lastScrollTurn = Date.distantPast
    @FocusState private var focusedEntry: UUID?
    @State private var showsKeyboardFocus = false
    @State private var pickedUpID: UUID?
    @State private var pendingRemoval: LaunchItem?
    @AppStorage("launchpad.keyboardHintSeen") private var hintSeen = false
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
        .onChange(of: dragCoordinator.state.isEditing) { _, editing in
            if !editing { pickedUpID = nil; selection = []; anchor = nil }
        }
        .onChange(of: category) { _, _ in pickedUpID = nil }
        .onDisappear {
            if dragCoordinator.state.phase != .idle {
                repository.cancelInteractiveMutation()
                dragCoordinator.reset()
            }
            dragSlots = nil
            showsInsertionGap = false
        }
        .confirmationDialog("移除 \(removal.count) 个启动台入口？", isPresented: Binding(get: { !removal.isEmpty }, set: { if !$0 { removal = [] } }), titleVisibility: .visible, presenting: removal) { entries in
            Button("移除入口", role: .destructive) { run(.remove, on: entries) }
            Button("取消", role: .cancel) { }
        } message: { entries in
            Text(AppBatchConfirmation.message(names: entries.map(\.displayName), consequence: "仅移除快捷入口。所选分组将解散，组内项目回到启动台。"))
        }
        .confirmationDialog(pendingRemoval.map { "移除“\($0.name)”？" } ?? "移除入口？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }), titleVisibility: .visible, presenting: pendingRemoval) { item in
            Button("移除入口", role: .destructive) { removeShortcut(item.id, capacity: repository.library.layout.capacity) }
        } message: { item in
            Text(item.category == .application ? "仅移除收藏的快捷入口，应用仍保留在 Mac 上。" : "仅移除启动台快捷入口，保留原始项目。")
        }
        .confirmationDialog(
            groupPendingDissolution.map { "解散“\($0.name)”？" } ?? "解散分组？",
            isPresented: Binding(
                get: { groupPendingDissolution != nil },
                set: { if !$0 { groupPendingDissolution = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("解散分组", role: .destructive) {
                guard let group = groupPendingDissolution else { return }
                performGroupDissolution(group.id, capacity: repository.library.layout.capacity)
                groupPendingDissolution = nil
            }
            Button("取消", role: .cancel) {
                groupPendingDissolution = nil
            }
        } message: {
            Text("组内的快捷入口会按当前顺序回到“\(category.sectionTitle)”，原始项目会保留。")
        }
    }

    @ViewBuilder
    private func gridContent(metrics: LaunchpadGridMetrics) -> some View {
        let pages = repository.pages(in: category, capacity: metrics.capacity)
        let currentPage = repository.selectedPage(for: category, capacity: metrics.capacity)
        let entries = pages[safe: currentPage]?.entries ?? []
        let displayedEntries = compactedEntries(entries)
        let availableGroups = repository.groups(in: category)
        let selected = entries.filter { selection.contains($0.id) }
        let editing = dragCoordinator.state.isEditing && openedGroupID == nil

        VStack(spacing: 8) {
            ZStack {
                if entries.isEmpty {
                    emptyAreaInteractionSurface

                    VStack(spacing: 0) {
                        OverviewToolIcon(.workspace, size: 56)
                        Text("还没有收藏的\(category.title)")
                            .font(.title3.weight(.semibold))
                            .padding(.top, 12)
                        Text(category.emptyDescription)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                        Button(category.addTitle, systemImage: "plus", action: onAddItem)
                            .buttonStyle(WorkspacePrimaryButtonStyle())
                            .disabled(!dragCoordinator.state.allowsAdding)
                            .padding(.top, 16)
                    }
                    .multilineTextAlignment(.center)
                    .padding(16)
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
                                        selected: selected,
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
                if editing {
                    Button("全选当前页") { selection = Set(entries.map(\.id)) }
                    Button("清除选择") { selection = [] }.disabled(selection.isEmpty)
                }
                if !editing {
                    Button(category.addTitle, systemImage: "plus", action: onAddItem)
                }
            }
            .background {
                LaunchpadInputMonitor(onKeyboardNavigation: { showsKeyboardFocus = $0 }) { direction in
                    guard !metrics.requiresScrolling,
                          !dragCoordinator.state.isDragging,
                          dragCoordinator.state.phase != .pressing,
                          Date().timeIntervalSince(lastScrollTurn) > 0.45 else { return }
                    lastScrollTurn = Date()
                    turnPage(direction: direction, metrics: metrics, carriesDraggedEntry: false)
                }
            }

            AppBatchFeedback(operation: batch)
            if editing && !selected.isEmpty {
                AppBatchBar(count: selected.count, clear: { selection = [] }) {
                    selectedActions(selected, groups: availableGroups)
                }
            } else if editing || !entries.isEmpty {
                HStack(spacing: 8) {
                    Button(dragCoordinator.state.isEditing ? "完成整理" : "整理项目", systemImage: dragCoordinator.state.isEditing ? "checkmark" : "arrow.up.and.down.and.arrow.left.and.right") {
                        if dragCoordinator.state.isEditing { exitEditing() } else { dragCoordinator.enterEditing() }
                    }.disabled(dragCoordinator.state.isDragging)
                    if let carried = pickedUpID.flatMap(entry(withID:)) {
                        Text(category == .application ? "已取起 \(carried.displayName) · 空格放置，回车成组" : "已取起 \(carried.displayName) · 空格放置").font(.caption).foregroundStyle(.secondary)
                    } else if !hintSeen {
                        Text("空格取起，方向键选择位置").font(.caption).foregroundStyle(.secondary)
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
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .appSelection($selection, visible: entries.map(\.id), enabled: editing && !batch.running,
                      actions: selectedCommands(selected, groups: availableGroups))
    }

    private enum BatchAction {
        case open, move(UUID), remove
        var title: String {
            switch self { case .open: "打开入口"; case .move: "移动入口"; case .remove: "移除入口" }
        }
    }

    @ViewBuilder private func selectedActions(_ entries: [LaunchEntry], groups: [LaunchGroup]) -> some View {
        Group {
            Button("打开 \(entries.count) 项") { run(.open, on: entries) }
            if category == .application {
                Menu("移到分组…") {
                    ForEach(groups) { group in Button(group.name) { run(.move(group.id), on: entries) } }
                    if entries.count >= 2 && entries.allSatisfy({ repository.item(withID: $0.id) != nil }) {
                        Button("新建分组") { createGroup(entries) }
                    }
                }.disabled(groups.isEmpty && (entries.count < 2 || entries.contains(where: { repository.item(withID: $0.id) == nil })))
            }
            Button("移除 \(entries.count) 项…", role: .destructive) { removal = entries }
        }.disabled(batch.running)
    }

    private func selectedCommands(_ entries: [LaunchEntry], groups: [LaunchGroup]) -> [AppCommand] {
        guard !entries.isEmpty && !batch.running else { return [] }
        return [AppCommand("打开所选 \(entries.count) 项") { run(.open, on: entries) },
                AppCommand("移除所选 \(entries.count) 项…") { removal = entries }] + groups.map { group in
            AppCommand("将所选 \(entries.count) 项移到“\(group.name)”") { run(.move(group.id), on: entries) }
        }
    }

    private func createGroup(_ entries: [LaunchEntry]) {
        guard entries.count >= 2 else { return }
        let capacity = repository.library.layout.capacity
        let ids = entries.map(\.id)
        batch.run(groups: [ids], title: "新建分组") { members in
            guard members.allSatisfy({ id in
                guard let item = repository.item(withID: id) else { return false }
                return item.category == category && item.groupID == nil
            }) else { throw AppBatchSkip("入口位置已变化，请重新选择") }
            try repository.completeGroupDrop(draggedID: members[1], targetID: members[0], category: category, capacity: capacity)
            if let group = repository.item(withID: members[0])?.groupID {
                for id in members.dropFirst(2) { repository.moveItem(id, toGroup: group, category: category, capacity: capacity) }
                focusedEntry = group
            }
            return [:]
        } completion: { selection.subtract($0) }
    }

    private func run(_ action: BatchAction, on entries: [LaunchEntry]) {
        if case .open = action, entries.count == 1, case .group(let group) = entries[0] {
            openedGroupID = group.id
            return
        }
        let capacity = repository.library.layout.capacity
        let opening = LaunchpadBatchOpen(entries)
        batch.run(ids: entries.map(\.id), title: action.title) { id in
            guard let entry = entry(withID: id) else { throw AppBatchSkip("入口已移动或移除") }
            switch action {
            case .remove:
                switch entry {
                case .item: repository.deleteItem(id, capacity: capacity)
                case .group: repository.dissolveGroup(id, capacity: capacity)
                }
            case .move(let group):
                guard case .item = entry, repository.group(withID: group) != nil else { throw AppBatchSkip("\(entry.displayName) 无法移入该分组") }
                repository.moveItem(id, toGroup: group, category: category, capacity: capacity)
            case .open:
                guard case .item = entry else { throw AppBatchSkip("\(entry.displayName) 是分组，请单独打开") }
                try await opening.run(id, in: repository) { _ = try await LaunchpadOpenService.open($0) }
            }
        } completion: { completed in
            selection.subtract(completed)
            focusedEntry = repository.rootEntries(in: category).first(where: { selection.contains($0.id) })?.id
                ?? repository.pages(in: category, capacity: capacity)[safe: repository.selectedPage(for: category, capacity: capacity)]?.entries.first?.id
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
        selected: [LaunchEntry],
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
            onRepair: onRepair,
            onRename: { rename(entry) },
            onMoveToGroup: { groupID in
                repository.moveItem(entry.id, toGroup: groupID, category: category, capacity: metrics.capacity)
            },
            onDelete: { pendingRemoval = repository.item(withID: entry.id) },
            onReveal: { reveal(entry) },
            onEditWebsite: {
                if case let .item(item) = entry { onEditWebsite(item) }
            },
            onDissolveGroup: { requestGroupDissolution(entry.id) },
            isSelected: selection.contains(entry.id),
            usesSelectionMenu: dragCoordinator.state.isEditing && selected.count > 1 && selection.contains(entry.id),
            selectionMenu: { selectedActions(selected, groups: availableGroups) }
        )
        .focusEffectDisabled(!showsKeyboardFocus)
        .focused($focusedEntry, equals: entry.id)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
            let delta: Int
            switch key.key {
            case .leftArrow: delta = -1
            case .rightArrow: delta = 1
            case .upArrow: delta = -metrics.columns
            default: delta = metrics.columns
            }
            Task { @MainActor in moveFocus(from: entry.id, by: delta, capacity: metrics.capacity) }
            return .handled
        }
        .onKeyPress(.space) {
            Task { @MainActor in
                if let pickedUpID { drop(pickedUpID, at: entry, group: false, capacity: metrics.capacity) }
                else { dragCoordinator.enterEditing(); pickedUpID = entry.id; hintSeen = true }
            }
            return .handled
        }
        .onKeyPress(keys: [.return]) { key in
            if key.modifiers.contains(.option), case .item(let item) = entry, !item.isAvailable { return .ignored }
            Task { @MainActor in
                if let pickedUpID {
                    let canGroup = category == .application && repository.item(withID: pickedUpID) != nil
                    drop(pickedUpID, at: entry, group: canGroup, capacity: metrics.capacity)
                } else { open(entry) }
            }
            return .handled
        }
        .onDeleteCommand {
            if dragCoordinator.state.isEditing && !selected.isEmpty { removal = selected }
            else if case .group = entry { requestGroupDissolution(entry.id) } else { pendingRemoval = repository.item(withID: entry.id) }
        }
        .accessibilityValue(pickedUpID == entry.id ? "已取起" : "")
        .accessibilityAction(named: Text("取起或放置")) {
            if let pickedUpID { drop(pickedUpID, at: entry, group: false, capacity: metrics.capacity) }
            else { dragCoordinator.enterEditing(); pickedUpID = entry.id }
        }
        .accessibilityAction(named: Text("与取起的应用成组")) {
            if let pickedUpID { drop(pickedUpID, at: entry, group: true, capacity: metrics.capacity) }
        }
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
                .onEnded { value in
                    guard !pointerStartsOnRemoveControl(entry: entry, value: value) else { return }
                    handlePointerEnded(entry: entry, metrics: metrics)
                }
        )
        .allowsWindowActivationEvents(!dragCoordinator.state.isEditing)
        .modifier(LaunchpadRepairOverlay(item: repository.item(withID: entry.id), editing: dragCoordinator.state.isEditing,
                                         focused: focusedEntry == entry.id, repair: onRepair))
    }

    private func moveFocus(from id: UUID, by delta: Int, capacity: Int) {
        let entries = repository.rootEntries(in: category)
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let next = min(max(0, index + delta), entries.count - 1)
        repository.setSelectedPage(next / capacity, for: category, capacity: capacity)
        let nextID = entries[next].id
        Task { @MainActor in await Task.yield(); focusedEntry = nextID }
    }

    private func drop(_ id: UUID, at target: LaunchEntry, group: Bool, capacity: Int) {
        guard id != target.id else { pickedUpID = nil; return }
        if group {
            do { try repository.completeGroupDrop(draggedID: id, targetID: target.id, category: category, capacity: capacity) }
            catch { onError(error) }
        } else if let index = repository.rootEntries(in: category).firstIndex(where: { $0.id == target.id }) {
            repository.beginInteractiveMutation()
            repository.moveRootEntry(id: id, toFlatIndex: index, category: category, capacity: capacity)
            repository.commitInteractiveMutation(category: category, capacity: capacity)
            focusedEntry = id
        }
        pickedUpID = nil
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
            if dragCoordinator.finishPress(entryID: entry.id) {
                open(entry)
            } else if dragCoordinator.state.phase == .editing {
                let page = repository.selectedPage(for: category, capacity: metrics.capacity)
                let ids = repository.pages(in: category, capacity: metrics.capacity)[safe: page]?.entries.map(\.id) ?? []
                let flags = NSEvent.modifierFlags
                selection = LaunchpadSelection.select(entry.id, visible: ids, current: selection, anchor: anchor,
                                                      extend: flags.contains(.shift), toggle: flags.contains(.command))
                if !flags.contains(.shift) || anchor == nil { anchor = entry.id }
                focusedEntry = entry.id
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
        HStack(spacing: 8) {
            Button(action: moveBackward) {
                Image(systemName: "chevron.left")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一页").help("上一页")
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
            .accessibilityLabel("下一页").help("下一页")
            .disabled(currentPage + 1 >= pageCount)
            .keyboardShortcut(.rightArrow, modifiers: [.command])
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .background(Color.secondary.opacity(0.07), in: Capsule())
    }
}

/// Keep the native keyboard focus indicator and horizontal page gestures scoped to this window.
private struct LaunchpadInputMonitor: NSViewRepresentable {
    let onKeyboardNavigation: (Bool) -> Void
    let onTurn: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onKeyboardNavigation: onKeyboardNavigation, onTurn: onTurn) }

    func makeNSView(context: Context) -> PassiveEventView {
        let view = PassiveEventView()
        context.coordinator.view = view
        context.coordinator.start()
        return view
    }

    func updateNSView(_ nsView: PassiveEventView, context: Context) {
        context.coordinator.isEnabled = context.environment.isEnabled
        context.coordinator.onKeyboardNavigation = onKeyboardNavigation
        context.coordinator.onTurn = onTurn
    }

    static func dismantleNSView(_ nsView: PassiveEventView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator {
        weak var view: NSView?
        var isEnabled = false
        var onKeyboardNavigation: (Bool) -> Void
        var onTurn: (Int) -> Void
        private var monitor: Any?

        init(onKeyboardNavigation: @escaping (Bool) -> Void, onTurn: @escaping (Int) -> Void) {
            self.onKeyboardNavigation = onKeyboardNavigation
            self.onTurn = onTurn
        }

        func start() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                // Window monitors also see gestures over the tool library and group overlay.
                guard let self, isEnabled, let view, let window = view.window, event.window === window,
                      window.attachedSheet == nil, !view.isHiddenOrHasHiddenAncestor else { return event }
                if event.type == .keyDown {
                    if [48, 123, 124, 125, 126].contains(event.keyCode) { self.onKeyboardNavigation(true) }
                    return event
                }
                if event.type != .scrollWheel {
                    self.onKeyboardNavigation(false)
                    return event
                }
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

enum LaunchpadSelection {
    static func select(_ id: UUID, visible: [UUID], current: Set<UUID>, anchor: UUID?, extend: Bool, toggle: Bool) -> Set<UUID> {
        if extend, let anchor, let first = visible.firstIndex(of: anchor), let last = visible.firstIndex(of: id) {
            let range = Set(visible[min(first, last)...max(first, last)])
            return toggle ? current.union(range) : range
        }
        return toggle ? current.symmetricDifference([id]) : [id]
    }
}
