import SwiftUI

struct TerminalTabBar: View {
    @ObservedObject var manager: TerminalManager
    let sessions: [TerminalSession]
    let move: (UUID, UUID) -> Void
    let requestClose: (TerminalSession) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(sessions) { session in
                            TerminalTab(session: session, selected: manager.selectedSessionID == session.id,
                                        select: { manager.select(session.id) }, close: { requestClose(session) })
                                .id(session.id)
                                .draggable(session.id.uuidString)
                                .dropDestination(for: String.self) { values, _ in
                                    guard let value = values.first, let source = UUID(uuidString: value),
                                          sessions.contains(where: { $0.id == source }) else { return false }
                                    move(source, session.id)
                                    return true
                                }
                        }
                    }
                }
                .onChange(of: manager.selectedSessionID, initial: true) { _, id in
                    if let id { reader.scrollTo(id) }
                }
            }
            Menu("所有会话", systemImage: "chevron.down") {
                ForEach(sessions) { session in
                    Button(session.title, systemImage: session.id == manager.selectedSessionID ? "checkmark" : session.kind.symbol) {
                        manager.select(session.id)
                    }
                }
            }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
            .help("选择终端会话")
        }
        .frame(height: 28)
        .padding(.horizontal, 8)
        Divider()
    }
}

private struct TerminalTab: View {
    @ObservedObject var session: TerminalSession
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false
    @FocusState private var closeFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Button(action: select) {
                Label(session.title, systemImage: session.kind.symbol)
                    .font(.callout.weight(selected ? .semibold : .regular)).lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if session.kind.isRemote {
                AppStatusBadge(session.connectionState.title, severity: session.connectionState.severity)
            }
            Button(action: close) { Image(systemName: "xmark").font(.caption) }
                .buttonStyle(.borderless)
                .focused($closeFocused)
                .opacity(hovering || closeFocused ? 1 : 0)
                .help("关闭 \(session.title)").accessibilityLabel("关闭 \(session.title)")
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(.primary.opacity(selected ? 0.08 : hovering ? 0.04 : 0), in: .rect(cornerRadius: 6))
        .onHover { hovering = $0 }
        .contextMenu {
            if session.kind.isRemote {
                Button("重新连接", systemImage: "arrow.clockwise") { session.activePane.reconnect() }
            }
            Button("关闭会话", systemImage: "xmark", action: close)
        }
    }
}

extension TerminalConnectionState {
    var severity: AppSeverity {
        switch self {
        case .starting, .connecting: .inProgress
        case .connected: .success
        case .disconnected: .neutral
        case .error: .error
        }
    }
}
