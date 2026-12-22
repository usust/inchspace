//
//  LaunchpadItemView.swift
//  inchspace
//

import AppKit
import SwiftUI

struct LaunchpadUnavailableBadge: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.palette).foregroundStyle(.black, AppSeverity.warning.color)
            .font(.system(size: 16, weight: .medium))
            .padding(3).background(AppTokens.surfaceCard, in: Circle())
            .accessibilityHidden(true)
    }
}

struct LaunchpadEntryCell<SelectionMenu: View>: View {
    let entry: LaunchEntry
    let groupItems: [LaunchItem]
    let availableGroups: [LaunchGroup]
    let isDragged: Bool
    let isGroupCandidate: Bool
    let isEditing: Bool
    let onOpen: () -> Void
    let onRepair: ((LaunchItem) -> Void)?
    let onRename: () -> Void
    let onMoveToGroup: (UUID) -> Void
    let onDelete: () -> Void
    let onReveal: () -> Void
    let onEditWebsite: () -> Void
    let onDissolveGroup: () -> Void
    let isSelected: Bool
    let usesSelectionMenu: Bool
    @ViewBuilder let selectionMenu: () -> SelectionMenu

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            iconContainer

            Text(entry.displayName)
                .font(.callout.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(isAvailable ? .primary : .secondary)
                .frame(maxWidth: 106)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            if isHovering && !isEditing {
                RoundedRectangle(cornerRadius: AppTokens.radiusPanel, style: .continuous)
                    .fill(Color.accentColor.opacity(0.055))
            }
        }
        .overlay {
            if isEditing && isSelected {
                RoundedRectangle(cornerRadius: AppTokens.radiusPanel).strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .pointerStyle(isEditing ? .grabIdle : nil)
        .accessibilityAddTraits(isEditing && isSelected ? .isSelected : [])
        .opacity(isDragged ? 0 : 1)
        .contentShape(Rectangle())
        .focusable()
        .onHover { isHovering = $0 }
        .contextMenu { if usesSelectionMenu { selectionMenu() } else { contextMenu } }
        .accessibilityElement(children: isEditing ? .contain : .combine)
        .help(isAvailable ? entry.displayName : "\(entry.displayName) · 目标不可用，右键编辑入口")
        .accessibilityLabel(isAvailable ? entry.displayName : "\(entry.displayName) · 目标不可用")
        .accessibilityHint(entryHint)
        .accessibilityAction { onOpen() }
        .accessibilityActions {
            if !isAvailable, case .item(let item) = entry, let onRepair { Button("编辑入口…") { onRepair(item) } }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovering)
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.75), value: isGroupCandidate)
    }

    private var iconContainer: some View {
        icon
            .frame(width: LaunchpadInteractionConstants.rootIconSize, height: LaunchpadInteractionConstants.rootIconSize)
            .scaleEffect(
                reduceMotion ? 1 : isGroupCandidate ? LaunchpadInteractionConstants.folderReadyScale
                    : (isHovering && !isEditing ? 1.035 : 1)
            )
            .shadow(
                color: .black.opacity(isHovering || isGroupCandidate ? 0.18 : 0.08),
                radius: isHovering || isGroupCandidate ? 10 : 4,
                y: isHovering || isGroupCandidate ? 5 : 2
            )
            .overlay {
                if isGroupCandidate {
                    RoundedRectangle(cornerRadius: AppTokens.radiusPanel, style: .continuous)
                        .fill(Color.accentColor.opacity(0.08))
                        .padding(-4)
                        .overlay {
                            RoundedRectangle(cornerRadius: AppTokens.radiusFloating, style: .continuous)
                                .stroke(Color.accentColor.opacity(0.75), lineWidth: 2)
                                .padding(-4)
                        }
                }
            }
            .overlay(alignment: .topTrailing) {
                if isEditing && !isDragged, case .item = entry {
                    LaunchpadRemoveButton(
                        accessibilityLabel: removeAccessibilityLabel,
                        helpText: removeHelpText,
                        action: removeFromWorkbench
                    )
                    .offset(LaunchpadRemoveControlLayout.badgeOffset)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    .zIndex(2)
                }
            }
            .overlay(alignment: .bottomTrailing) { if !isAvailable { LaunchpadUnavailableBadge() } }
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.12),
                value: isEditing && !isDragged
            )
    }

    @ViewBuilder
    private var icon: some View {
        switch entry {
        case let .item(item):
            LaunchpadIconImage(item: item, size: 68)
                .saturation(item.isAvailable ? 1 : 0)
        case .group:
            LaunchpadGroupIcon(items: groupItems)
        }
    }

    @ViewBuilder
    private var contextMenu: some View {
        switch entry {
        case let .item(item):
            Button("打开", systemImage: "arrow.up.forward.app", action: onOpen)
            AppCopyButton("复制名称") { entry.displayName }
            Button("重命名…", systemImage: "pencil", action: onRename)

            if !availableGroups.isEmpty {
                Menu("移动到分组", systemImage: "folder.badge.plus") {
                    ForEach(availableGroups) { group in
                        Button(group.name) { onMoveToGroup(group.id) }
                    }
                }
            }

            switch item.target {
            case .application, .directory:
                if !item.isAvailable, let onRepair { Button("重新定位…", systemImage: "folder") { onRepair(item) } }
                Button("在访达中显示", systemImage: "finder", action: onReveal)
            case .website:
                Button("编辑网站…", systemImage: "slider.horizontal.3", action: onEditWebsite)
            }

            Divider()
            Button(item.category == .application ? "从收藏移除" : "从启动台移除", systemImage: "trash", role: .destructive, action: onDelete)

        case .group:
            Button("打开分组", systemImage: "folder", action: onOpen)
            AppCopyButton("复制名称") { entry.displayName }
            Button("重命名…", systemImage: "pencil", action: onRename)
            Divider()
            Button("解散分组", systemImage: "square.grid.2x2", action: onDissolveGroup)
        }
    }

    private var isAvailable: Bool {
        if case let .item(item) = entry { return item.isAvailable }
        return true
    }

    private var entryHint: String {
        if isEditing { return "空格取起，方向键选择位置，再按空格放置" }
        return switch entry {
        case .item: "按回车打开，空格取起，⌘E 整理"
        case .group: "按回车打开分组，空格取起，⌘E 整理"
        }
    }

    private var removeAccessibilityLabel: String {
        switch entry {
        case let .item(item): item.category == .application ? "从收藏移除 \(item.name)" : "从启动台移除 \(item.name)"
        case .group: "解散分组 \(entry.displayName)"
        }
    }

    private var removeHelpText: String {
        switch entry {
        case let .item(item): item.category == .application ? "从收藏移除应用" : "从启动台移除快捷入口"
        case .group: "解散分组并保留其中的快捷入口"
        }
    }

    private func removeFromWorkbench() {
        switch entry {
        case .item: onDelete()
        case .group: onDissolveGroup()
        }
    }
}

enum LaunchpadRemoveControlLayout {
    static let visualSize: CGFloat = 18
    static let symbolSize: CGFloat = visualSize / 2
    static let hitSize = AppTokens.minRowHeight
    private static let cornerInset = visualSize * 0.45

    static var badgeOffset: CGSize {
        CGSize(
            width: hitSize / 2 - cornerInset,
            height: cornerInset - hitSize / 2
        )
    }

    static func hitFrame(in cellFrame: CGRect, iconSize: CGFloat) -> CGRect {
        CGRect(
            x: cellFrame.midX + iconSize / 2 - cornerInset - hitSize / 2,
            y: cellFrame.minY + cornerInset - hitSize / 2,
            width: hitSize,
            height: hitSize
        )
    }
}

struct LaunchpadRemoveButton: View {
    let accessibilityLabel: String
    let helpText: String
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.red)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(
                width: LaunchpadRemoveControlLayout.visualSize,
                height: LaunchpadRemoveControlLayout.visualSize
            )
            .frame(
                width: LaunchpadRemoveControlLayout.hitSize,
                height: LaunchpadRemoveControlLayout.hitSize
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovering && !reduceMotion ? 1.05 : 1)
        .shadow(color: .black.opacity(isHovering ? 0.2 : 0.14), radius: 2, y: 1)
        .onHover { isHovering = $0 }
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
    }
}

extension EnvironmentValues {
    @Entry var pauseWebsiteIcons = false
}

struct LaunchpadIconImage: View {
    @Environment(\.pauseWebsiteIcons) private var paused
    let item: LaunchItem
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .scaledToFit()
            } else {
                AppIconTile(symbol: item.category.librarySymbol, size: size)
            }
        }
        .frame(width: size, height: size)
        .task(id: paused && item.category == .website ? nil : item.iconCacheKey) {
            guard !paused || item.category != .website else { return }
            let loaded = await LaunchpadIconProvider.shared.image(for: item)
            if !Task.isCancelled { image = loaded }
        }
    }

}

struct LaunchpadGroupIcon: View {
    let items: [LaunchItem]

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: AppTokens.radiusPanel, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
                .appSurface(cornerRadius: AppTokens.radiusPanel)

            if items.isEmpty {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                    .frame(width: 52, height: 52)
            } else {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(16), spacing: 4), count: 3),
                    spacing: 4
                ) {
                    ForEach(0..<9, id: \.self) { index in
                        if items.indices.contains(index) {
                            LaunchpadIconImage(item: items[index], size: 16)
                        } else {
                            Color.clear
                                .frame(width: 16, height: 16)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .frame(width: 60, height: 60)
        .frame(width: 68, height: 68)
    }
}

struct LaunchpadFloatingPreview: View {
    let entry: LaunchEntry
    let groupItems: [LaunchItem]
    let isGroupCandidate: Bool

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 8) {
                Group {
                    switch entry {
                    case let .item(item): LaunchpadIconImage(item: item, size: 72)
                    case .group: LaunchpadGroupIcon(items: groupItems)
                    }
                }
                .frame(width: 72, height: 72)
                Text(entry.displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .frame(width: 110)
            }
            // The outer view is positioned by the dragged icon center. Moving
            // the inner icon down by 20pt aligns its 36pt center with the
            // 112pt container center used by SwiftUI's `position` modifier.
            .offset(y: 20)
        }
        .frame(
            width: 112,
            height: 112,
            alignment: .top
        )
        .scaleEffect(isGroupCandidate ? 1.08 : 1.04)
        .opacity(0.94)
        .shadow(color: .black.opacity(0.28), radius: 18, y: 9)
        .transaction { transaction in
            transaction.animation = nil
        }
    }
}

struct LaunchpadPositionedFloatingPreview: View {
    let entry: LaunchEntry
    let groupItems: [LaunchItem]
    let isGroupCandidate: Bool
    @ObservedObject var dragPosition: LaunchpadDragPosition
    var scale: CGFloat = 1

    var body: some View {
        if let location = dragPosition.location {
            LaunchpadFloatingPreview(
                entry: entry,
                groupItems: groupItems,
                isGroupCandidate: isGroupCandidate
            )
            .scaleEffect(scale)
            .position(location)
        }
    }
}


/// Kept outside the drag gesture, so a repair click cannot also launch the old target.
struct LaunchpadRepairOverlay: ViewModifier {
    let item: LaunchItem?
    let editing: Bool
    let focused: Bool
    let repair: ((LaunchItem) -> Void)?
    @State private var hovered = false

    func body(content: Content) -> some View {
        if let item, !item.isAvailable, !editing, let repair {
            let title = item.category == .website ? "编辑网站" : "重新定位"
            content
                .onKeyPress(keys: [.return]) { key in
                    guard key.modifiers.contains(.option) else { return .ignored }
                    repair(item)
                    return .handled
                }
                .overlay(alignment: .top) {
                    if hovered || focused {
                        Button(title) { repair(item) }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                            .accessibilityLabel("\(title) · \(item.name)").help("\(title)（⌥↩）")
                    }
                }.onHover { hovered = $0 }
        } else { content }
    }
}
