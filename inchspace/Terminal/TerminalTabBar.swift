import SwiftUI

struct TerminalTabBar: View {
    @ObservedObject var manager: TerminalManager
    let sessions: [TerminalSession]
    let move: (UUID, UUID) -> Void
    let rename: (TerminalSession) -> Void
    let findTabs: () -> Void
    let requestClose: (TerminalSession) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(sessions) { session in
                            TerminalTab(session: session, selected: manager.selectedSessionID == session.id,
                                        select: { manager.select(session.id) }, rename: { rename(session) }, close: { requestClose(session) })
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
                .onChange(of: sessions.map(\.id)) { _, _ in
                    if let id = manager.selectedSessionID { reader.scrollTo(id) }
                }
            }
            Menu("所有会话", systemImage: "chevron.down") {
                Button("查找已打开的标签页…", systemImage: "magnifyingglass", action: findTabs)
                Divider()
                ForEach(sessions.enumerated(), id: \.element.id) { index, session in
                    let identity = if case let .ssh(_, endpoint) = session.kind { " · " + endpoint } else { "" }
                    Button("\(index + 1) · \(session.tabTitle)\(identity)", systemImage: session.id == manager.selectedSessionID ? "checkmark" : (session.isTabPinned ? "pin.fill" : session.kind.symbol)) {
                        manager.select(session.id)
                    }.help(session.tabDetails)
                }
            }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
            .help("查找或选择已打开的终端标签页")
        }
        .frame(height: 28)
        .padding(.horizontal, 12).padding(.vertical, 6).background(AppTokens.surfaceInset)
        Divider()
    }
}

private struct TerminalTab: View {
    @ObservedObject var session: TerminalSession
    let selected: Bool
    let select: () -> Void
    let rename: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) {
                HStack(spacing: 5) {
                    if session.tabColor != .none {
                        Circle().fill(session.tabColor.color).frame(width: 8, height: 8)
                    }
                    if session.isTabPinned { Image(systemName: "pin.fill").font(.caption) }
                    Label(session.tabTitle, systemImage: session.kind.symbol)
                        .font(.callout.weight(selected ? .semibold : .regular)).lineLimit(1)
                        .truncationMode(.middle).frame(maxWidth: 160)
                    if session.kind.isRemote {
                        AppStatusBadge(session.connectionState.title, severity: session.connectionState.severity)
                    }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(session.tabDetails).accessibilityLabel(session.tabDetails)
            .accessibilityValue(session.kind.isRemote ? session.connectionState.title : "")
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button(action: close) {
                Image(systemName: "xmark").font(.caption).frame(width: 22, height: 22).contentShape(Rectangle())
            }
                .buttonStyle(.borderless)
                .foregroundStyle(hovering ? .primary : .secondary)
                .help("关闭 \(session.tabTitle)").accessibilityLabel("关闭 \(session.tabTitle)")
        }
        .padding(.leading, 10).padding(.trailing, 4)
        .frame(height: 28)
        .background(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08), in: .rect(cornerRadius: 7))
        .onHover { hovering = $0 }
        .contextMenu {
            TerminalTabOptions(session: session, rename: rename)
            Divider()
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
