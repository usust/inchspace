//
//  LaunchpadGroupOverlay.swift
//  inchspace
//
//  分组浮层：内部插入排序、拖出主页面、重命名和 Esc/外部点击关闭。
//

import SwiftUI

struct LaunchpadGroupOverlay: View {
    let group: LaunchGroup
    @ObservedObject var repository: LaunchpadRepository
    @ObservedObject var dragCoordinator: LaunchpadDragCoordinator
    let pageCapacity: Int
    let onOpenItem: (LaunchItem) -> Void
    var onRepair: ((LaunchItem) -> Void)? = nil
    let onRenameItem: (LaunchItem) -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var pendingRemoval: LaunchItem?
    @FocusState private var focusedID: UUID?
    @State private var name: String
    @State private var itemFrames = LaunchpadFrameStore()
    @State private var dragSlots: LaunchpadDragSlotSnapshot?
    @State private var isOutside = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        group: LaunchGroup,
        repository: LaunchpadRepository,
        dragCoordinator: LaunchpadDragCoordinator,
        pageCapacity: Int,
        onOpenItem: @escaping (LaunchItem) -> Void,
        onRepair: ((LaunchItem) -> Void)? = nil,
        onRenameItem: @escaping (LaunchItem) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.group = group
        self.repository = repository
        self.dragCoordinator = dragCoordinator
        self.pageCapacity = pageCapacity
        self.onOpenItem = onOpenItem
        self.onRepair = onRepair
        self.onRenameItem = onRenameItem
        self.onDismiss = onDismiss
        _name = State(initialValue: group.name)
    }

    var body: some View {
        GeometryReader { outerProxy in
            ZStack {
                Color.black.opacity(0.16)
                    .ignoresSafeArea()
                    .onTapGesture(perform: close)

                VStack(spacing: 16) {
                    HStack(spacing: 12) {
                        AppIconTile(symbol: "folder", size: 40)
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("分组名称", text: $name)
                                .font(.title2.weight(.semibold))
                                .textFieldStyle(.plain)
                                .onSubmit(saveName)
                                .help("编辑分组名称")
                            if LaunchpadRepository.normalizedName(name) == nil {
                                Text("名称不能为空，关闭时将保留原名称。")
                                    .font(.caption).foregroundStyle(AppSeverity.error.color)
                            } else {
                                Text("\(group.itemIDs.count) 个应用")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button("关闭分组", systemImage: "xmark", action: close)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle).help("关闭分组")
                    }

                    Divider()
                    groupGrid
                }
                .padding(24)
                .frame(
                    width: max(0, min(outerProxy.size.width - 32, max(outerProxy.size.width * 0.72, 460), 720)),
                    height: max(0, min(outerProxy.size.height - 32, max(outerProxy.size.height * 0.65, 360), 570)),
                    alignment: .top
                )
                .background(reduceTransparency ? AnyShapeStyle(AppTokens.surfaceCard) : AnyShapeStyle(.regularMaterial), in: .rect(cornerRadius: AppTokens.radiusFloating))
                .shadow(color: .black.opacity(0.14), radius: 28, y: 12)
                .contentShape(RoundedRectangle(cornerRadius: AppTokens.radiusFloating, style: .continuous))
                .onTapGesture { }
            }
        }
        .confirmationDialog(pendingRemoval.map { "移除“\($0.name)”？" } ?? "移除入口？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }), titleVisibility: .visible, presenting: pendingRemoval) { item in
            Button("移除入口", role: .destructive) { removeGroupItem(item.id) }
        } message: { _ in Text("将从收藏中移除此入口，应用仍保留在 Mac 上。") }
        .onExitCommand(perform: close)
        .onDisappear {
            if dragCoordinator.state.isDraggingFromGroup {
                repository.cancelInteractiveMutation()
                dragCoordinator.finishDrag()
            }
            dragSlots = nil
            saveName()
        }
    }

    private var groupGrid: some View {
        GeometryReader { proxy in
            let members = repository.items(in: group.id)
            let columns = max(3, min(6, Int(proxy.size.width / 105)))

            ZStack {
                Color.clear
                    .contentShape(Rectangle())

                if members.isEmpty {
                    ContentUnavailableView("空分组", systemImage: "folder")
                } else {
                    ScrollView {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns),
                            spacing: 20
                        ) {
                            ForEach(members) { item in
                                groupItemCell(item, bounds: CGRect(origin: .zero, size: proxy.size))
                            }
                        }
                        .padding(12)
                        .animation(
                            reduceMotion ? nil : .easeOut(duration: 0.16),
                            value: group.itemIDs
                        )
                    }
                }

                if dragCoordinator.state.isDraggingFromGroup,
                   let draggedItemID = dragCoordinator.state.draggedEntryID,
                   let item = repository.item(withID: draggedItemID) {
                    LaunchpadPositionedGroupPreview(
                        item: item,
                        isOutside: isOutside,
                        dragPosition: dragCoordinator.dragPosition
                    )
                    .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "group-grid")
            .simultaneousGesture(
                SpatialTapGesture(coordinateSpace: .named("group-grid"))
                    .onEnded { value in
                        guard dragCoordinator.state.isEditing else { return }
                        let tappedItem = members.contains { item in
                            itemFrames[item.id]?.contains(value.location) == true
                        }
                        if !tappedItem { finishEditing() }
                    }
            )
        }
    }

    private func groupItemCell(_ item: LaunchItem, bounds: CGRect) -> some View {
        let isDragged = dragCoordinator.state.isDraggingFromGroup
            && dragCoordinator.state.draggedEntryID == item.id

        return VStack(spacing: 8) {
            LaunchpadIconImage(item: item, size: 58)
                .saturation(item.isAvailable ? 1 : 0)
                .overlay(alignment: .bottomTrailing) { if !item.isAvailable { LaunchpadUnavailableBadge() } }
                .overlay(alignment: .topTrailing) {
                    if dragCoordinator.state.isEditing && !isDragged {
                        LaunchpadRemoveButton(
                            accessibilityLabel: "从收藏移除 \(item.name)",
                            helpText: "从收藏移除应用",
                            action: { pendingRemoval = item }
                        )
                        .offset(LaunchpadRemoveControlLayout.badgeOffset)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                        .zIndex(2)
                    }
                }
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.12),
                    value: dragCoordinator.state.isEditing && !isDragged
                )

            Text(item.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 88)
        }
        .frame(maxWidth: .infinity, minHeight: 92, maxHeight: 92, alignment: .top)
        .opacity(isDragged ? 0 : 1)
        .contentShape(Rectangle())
        .contextMenu {
            Button("打开", systemImage: "arrow.up.forward.app") { onOpenItem(item) }
            if !item.isAvailable, let onRepair {
                Button(item.category == .website ? "编辑网站…" : "重新定位…", systemImage: item.category.librarySymbol) { onRepair(item) }
            }
            Button("重命名…", systemImage: "pencil") { onRenameItem(item) }
            Button("移出分组", systemImage: "arrowshape.turn.up.right") {
                moveOut(item.id)
            }
            Button("向前移动") { move(item, by: -1) }
            Button("向后移动") { move(item, by: 1) }
            Divider()
            Button("从收藏移除", systemImage: "trash", role: .destructive) {
                pendingRemoval = item
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("group-grid"))
        } action: { frame in
            itemFrames[item.id] = frame
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("group-grid"))
                .onChanged { value in
                    handlePointerChanged(item: item, value: value, bounds: bounds)
                }
                .onEnded { _ in handlePointerEnded(item) }
        )
        .allowsWindowActivationEvents(!dragCoordinator.state.isEditing)
        .focusable()
        .focused($focusedID, equals: item.id)
        .accessibilityElement(children: dragCoordinator.state.isEditing ? .contain : .combine)
        .help(item.isAvailable ? item.name : "\(item.name) · 目标不可用，右键编辑入口")
        .accessibilityLabel(item.isAvailable ? item.name : "\(item.name) · 目标不可用")
        .accessibilityActions {
            if !item.isAvailable, let onRepair { Button("编辑入口…") { onRepair(item) } }
        }
        .onDeleteCommand { pendingRemoval = item }
        .accessibilityAction(named: Text("向前移动")) { move(item, by: -1) }
        .accessibilityAction(named: Text("向后移动")) { move(item, by: 1) }
        .accessibilityAction { onOpenItem(item) }
        .onKeyPress(keys: [.return]) { key in
            guard !dragCoordinator.state.isEditing, !key.modifiers.contains(.option) else { return .ignored }
            onOpenItem(item)
            return .handled
        }
        .modifier(LaunchpadRepairOverlay(item: item, editing: dragCoordinator.state.isEditing, focused: focusedID == item.id, repair: onRepair))
    }

    private func handlePointerChanged(item: LaunchItem, value: DragGesture.Value, bounds: CGRect) {
        guard !pointerStartsOnRemoveControl(item: item, value: value) else { return }

        if dragCoordinator.state.phase == .idle {
            dragCoordinator.beginPress(entryID: item.id, location: value.startLocation)
            return
        }

        if dragCoordinator.state.phase == .pressing {
            guard dragCoordinator.state.pressedEntryID == item.id else { return }
            dragCoordinator.updatePress(entryID: item.id, location: value.location)
            return
        }

        if dragCoordinator.state.phase == .editing {
            let distance = hypot(
                value.location.x - value.startLocation.x,
                value.location.y - value.startLocation.y
            )
            guard distance > LaunchpadInteractionConstants.dragStartDistance else { return }
            let members = repository.items(in: group.id)
            guard let sourceIndex = members.firstIndex(where: { $0.id == item.id }) else { return }
            repository.beginInteractiveMutation()
            dragSlots = makeDragSlots()
            dragCoordinator.beginDrag(
                entryID: item.id,
                pageIndex: 0,
                proposedIndex: sourceIndex,
                fromGroup: true
            )
        }

        guard dragCoordinator.state.isDraggingFromGroup,
              dragCoordinator.state.draggedEntryID == item.id else { return }
        dragCoordinator.updatePointer(value.location, pageIndex: 0)
        let pointerIsOutside = !bounds.insetBy(dx: -34, dy: -34).contains(value.location)
        if isOutside != pointerIsOutside {
            isOutside = pointerIsOutside
        }

        if dragSlots == nil { dragSlots = makeDragSlots() }
        guard !isOutside,
              let slots = dragSlots,
              let proposedIndex = LaunchpadLayoutEngine.proposedSlotIndex(
                  at: value.location,
                  in: slots.frames,
                  currentIndex: dragCoordinator.state.proposedIndex,
                  hysteresis: LaunchpadInteractionConstants.reorderHysteresis
              ),
              proposedIndex != dragCoordinator.state.proposedIndex else { return }
        repository.reorderItem(in: group.id, itemID: item.id, to: proposedIndex)
        dragCoordinator.updateProposedIndex(proposedIndex, pageIndex: 0)
    }

    private func pointerStartsOnRemoveControl(
        item: LaunchItem,
        value: DragGesture.Value
    ) -> Bool {
        guard dragCoordinator.state.isEditing,
              dragCoordinator.state.draggedEntryID != item.id,
              let cellFrame = itemFrames[item.id] else { return false }
        return LaunchpadRemoveControlLayout.hitFrame(in: cellFrame, iconSize: 58)
            .insetBy(dx: -2, dy: -2)
            .contains(value.startLocation)
    }

    private func handlePointerEnded(_ item: LaunchItem) {
        if dragCoordinator.state.isDraggingFromGroup,
           dragCoordinator.state.draggedEntryID == item.id {
            finishGroupDrag(item.id)
        } else if dragCoordinator.finishPress(entryID: item.id) {
            onOpenItem(item)
        }
    }

    private func makeDragSlots() -> LaunchpadDragSlotSnapshot? {
        let members = repository.items(in: group.id)
        let frames = members.compactMap { itemFrames[$0.id] }
        guard !frames.isEmpty, frames.count == members.count else { return nil }
        return LaunchpadDragSlotSnapshot(
            pageIndex: 0,
            entryIDs: members.map(\.id),
            frames: frames
        )
    }

    private func finishGroupDrag(_ itemID: UUID) {
        if isOutside {
            moveOut(itemID)
        }
        repository.commitInteractiveMutation(category: group.category, capacity: pageCapacity)
        dragSlots = nil
        isOutside = false
        dragCoordinator.finishDrag()
        if repository.group(withID: group.id) == nil { onDismiss() }
    }

    private func move(_ item: LaunchItem, by delta: Int) {
        guard let index = group.itemIDs.firstIndex(of: item.id) else { return }
        repository.beginInteractiveMutation()
        repository.reorderItem(in: group.id, itemID: item.id, to: index + delta)
        repository.commitInteractiveMutation(category: group.category, capacity: pageCapacity)
    }

    private func moveOut(_ itemID: UUID) {
        let page = repository.selectedPage(for: group.category, capacity: pageCapacity)
        let insertionIndex = min(
            (page + 1) * pageCapacity,
            repository.rootEntries(in: group.category).count
        )
        repository.moveItemOutOfGroup(itemID, insertAt: insertionIndex, capacity: pageCapacity)
    }

    private func removeGroupItem(_ itemID: UUID) {
        dragCoordinator.cancelPress()
        if reduceMotion {
            repository.deleteItem(itemID, capacity: pageCapacity)
        } else {
            withAnimation(.easeOut(duration: 0.16)) {
                repository.deleteItem(itemID, capacity: pageCapacity)
            }
        }
        if repository.group(withID: group.id) == nil { onDismiss() }
    }

    private func saveName() {
        guard let trimmed = LaunchpadRepository.normalizedName(name), trimmed != group.name else { return }
        repository.renameGroup(id: group.id, to: trimmed)
    }

    private func finishEditing() {
        repository.cancelInteractiveMutation()
        dragSlots = nil
        isOutside = false
        dragCoordinator.reset()
        saveName()
        repository.saveImmediately()
    }

    private func close() {
        if dragCoordinator.state.isDraggingFromGroup {
            repository.cancelInteractiveMutation()
            dragCoordinator.finishDrag()
        } else {
            dragCoordinator.cancelPress()
        }
        dragSlots = nil
        isOutside = false
        saveName()
        onDismiss()
    }
}

private struct LaunchpadPositionedGroupPreview: View {
    let item: LaunchItem
    let isOutside: Bool
    @ObservedObject var dragPosition: LaunchpadDragPosition

    var body: some View {
        if let location = dragPosition.location {
            VStack(spacing: 8) {
                LaunchpadIconImage(item: item, size: 62)
                Text(item.name).font(.caption).lineLimit(1)
            }
            .opacity(0.95)
            .scaleEffect(isOutside ? 1.10 : 1.04)
            .shadow(color: .black.opacity(0.25), radius: 14, y: 7)
            .position(location)
            .transaction { transaction in
                transaction.animation = nil
            }
        }
    }
}
