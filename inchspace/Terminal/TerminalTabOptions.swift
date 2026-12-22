import SwiftUI

enum TerminalTabColor: String, CaseIterable, Identifiable {
    case none = "无标记", red = "红色", orange = "橙色", yellow = "黄色", green = "绿色", blue = "蓝色", purple = "紫色"
    var id: Self { self }
    var color: Color {
        switch self {
        case .none: .secondary
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        }
    }
}

/// The manager keeps creation order for SSH session reuse. Every visible order, key
/// equivalent and drag operation instead uses this window's ordered, live session IDs.
struct TerminalTabOrder {
    let ids: [UUID]
    private let pinned: Set<UUID>

    init(sessions: [TerminalSession], saved: String) {
        var remaining = Set(sessions.map(\.id))
        let restored = saved.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
            .filter { remaining.remove($0) != nil }
        let order = restored + sessions.map(\.id).filter { remaining.contains($0) }
        let fixed = Set(sessions.filter(\.isTabPinned).map(\.id))
        ids = order.filter(fixed.contains) + order.filter { !fixed.contains($0) }
        pinned = fixed
    }

    func moving(_ source: UUID, to target: UUID) -> String? {
        guard let from = ids.firstIndex(of: source), let destination = ids.firstIndex(of: target) else { return nil }
        // Dragging across the boundary moves to its nearest edge and never toggles pinning.
        let to = pinned.contains(source) ? min(pinned.count - 1, destination) : max(pinned.count, destination)
        guard from != to else { return nil }
        var moved = ids
        moved.remove(at: from)
        moved.insert(source, at: to)
        return moved.map(\.uuidString).joined(separator: ",")
    }

    func relative(to id: UUID?, offset: Int) -> UUID? {
        guard let id, let index = ids.firstIndex(of: id) else { return nil }
        return ids[(index + offset % ids.count + ids.count) % ids.count]
    }

    func neighbor(afterClosing id: UUID) -> UUID? {
        guard ids.count > 1, let index = ids.firstIndex(of: id) else { return nil }
        return ids[index + 1 < ids.count ? index + 1 : index - 1]
    }
}

struct TerminalTabOptions: View {
    @ObservedObject var session: TerminalSession
    let rename: () -> Void

    var body: some View {
        Button("重命名标签…", systemImage: "pencil", action: rename)
        if session.tabName != nil {
            Button("恢复自动标题", systemImage: "arrow.uturn.backward") { session.renameTab("") }
        }
        Button(session.isTabPinned ? "取消固定标签" : "固定标签", systemImage: session.isTabPinned ? "pin.slash" : "pin") {
            session.isTabPinned.toggle()
        }
        Menu("标签颜色", systemImage: "circle.grid.2x2") {
            Picker("标签颜色", selection: $session.tabColor) {
                ForEach(TerminalTabColor.allCases) { marker in
                    Label {
                        Text(marker.rawValue)
                    } icon: {
                        Image(systemName: marker == .none ? "circle.slash" : "circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(marker.color)
                    }.tag(marker)
                }
            }.pickerStyle(.inline).labelsHidden()
        }
    }
}
