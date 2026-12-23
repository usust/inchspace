import SwiftUI

struct PinnedToolsEditor: View {
    private enum Control: Hashable {
        case move(SidebarDestination, PinnedTools.Movement)
        case unpin(SidebarDestination)
        case done
    }

    @Environment(\.dismiss) private var dismiss
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()
    @FocusState private var focus: Control?
    @State private var requestedFocus: Control?

    var body: some View {
        let items = pins.destinations
        // macOS inset lists reserve 10 pt before the first row, in addition to content margins.
        let topInset: CGFloat = 10
        let listHeight = AppTokens.minRowHeight * 7 + topInset
        AppEditorSheet("整理工具收藏", subtitle: "拖动或用箭头调整顺序。总览选择「收藏」时显示前 6 项。", width: AppTokens.sheetCompact) {
            ScrollViewReader { proxy in
                List {
                    ForEach(items.enumerated(), id: \.element) { index, item in
                        row(item, index: index, count: items.count).id(item)
                    }
                    .onMove { offsets, destination in
                        if let item = pins.move(from: offsets, to: destination, in: items) {
                            didMove(item, using: .up)
                        }
                    }
                }
                .listStyle(.inset)
                .contentMargins(.vertical, 0, for: .scrollContent)
                .frame(minHeight: AppTokens.minRowHeight * 5 + topInset, idealHeight: listHeight, maxHeight: listHeight)
                .overlay {
                    if items.isEmpty {
                        AppEmptyState("还没有收藏的工具", symbol: "pin",
                                      description: "在「全部工具」中点按工具旁的图钉即可添加。")
                    }
                }
                .task(id: items) {
                    guard let requestedFocus else { return }
                    switch requestedFocus {
                    case .move(let item, _), .unpin(let item):
                        // An offscreen row has to be mounted before its button can take focus.
                        proxy.scrollTo(item)
                        await Task.yield()
                    case .done: break
                    }
                    guard !Task.isCancelled else { return }
                    focus = requestedFocus
                    self.requestedFocus = nil
                }
            }
        } footer: {
            Text("共 \(items.count) 项，调整立即生效").font(.callout).foregroundStyle(.secondary).monospacedDigit()
            Button("完成") { dismiss() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.cancelAction).focused($focus, equals: .done)
        }
    }

    private func row(_ item: SidebarDestination, index: Int, count: Int) -> some View {
        HStack(spacing: AppTokens.inlineGap) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).accessibilityHidden(true)
            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing).accessibilityHidden(true)
            OverviewToolIcon(item, size: 28)
            Text(item.title).fontWeight(.medium).lineLimit(1)
                .accessibilityValue("第 \(index + 1) 项，共 \(count) 项")
            Spacer(minLength: 0)
            moveButton(item, .first, title: "移到首位", symbol: "arrow.up.to.line").disabled(index == 0)
            moveButton(item, .up, title: "向上移动", symbol: "chevron.up").disabled(index == 0)
            moveButton(item, .down, title: "向下移动", symbol: "chevron.down").disabled(index + 1 == count)
            Button { unpin(item) } label: {
                Label("取消固定 · \(item.title)", systemImage: "pin.slash")
                    .labelStyle(.iconOnly).frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .focused($focus, equals: .unpin(item)).help("取消固定")
            .accessibilityIdentifier("workspace.pins.\(item.rawValue).unpin")
        }
        .buttonStyle(.borderless)
        .frame(height: AppTokens.minRowHeight)
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
    }

    private func moveButton(_ item: SidebarDestination, _ movement: PinnedTools.Movement,
                            title: String, symbol: String) -> some View {
        Button {
            if pins.move(item, movement) { didMove(item, using: movement) }
        } label: {
            Label("\(title) · \(item.title)", systemImage: symbol)
                .labelStyle(.iconOnly).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .focused($focus, equals: .move(item, movement)).help(title)
        .accessibilityIdentifier("workspace.pins.\(item.rawValue).\(movement)")
    }

    private func didMove(_ item: SidebarDestination, using movement: PinnedTools.Movement) {
        let items = pins.destinations
        guard let index = items.firstIndex(of: item) else { return }
        let down = index == 0 || (movement == .down && index + 1 < items.count)
        requestedFocus = .move(item, down ? .down : .up)
        AccessibilityNotification.Announcement("\(item.title)已移至第 \(index + 1) 项，共 \(items.count) 项").post()
    }

    private func unpin(_ item: SidebarDestination) {
        guard let index = pins.destinations.firstIndex(of: item) else { return }
        pins.unpin(item)
        let remaining = pins.destinations
        requestedFocus = remaining.isEmpty ? .done : .unpin(remaining[min(index, remaining.count - 1)])
        AccessibilityNotification.Announcement("已取消固定\(item.title)，剩余 \(remaining.count) 项").post()
    }
}
