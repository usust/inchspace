import Foundation

/// The search panel holds display metadata only. Recheck the live tab immediately
/// before selecting it, since mounting a newly created pane can start a process.
struct TerminalTabSearch {
    struct Request: Identifiable {
        let id = UUID()
    }

    struct Target: Equatable {
        let id: UUID
        private let instance: ObjectIdentifier

        init(_ session: TerminalSession) {
            id = session.id
            instance = ObjectIdentifier(session)
        }

        func isAvailable(_ session: TerminalSession?, query: String) -> Bool {
            guard let session, id == session.id, instance == ObjectIdentifier(session),
                  session.canSwitchWithoutStarting else { return false }
            return matches(session.tabTitle, query: query)
        }
    }

    struct Row: Identifiable, Equatable {
        var id: UUID { target.id }
        let target: Target
        let number: Int
        let title: String
        let remote: Bool
        let pinned: Bool
        let color: TerminalTabColor
        let paneCount: Int
        let available: Bool
        let current: Bool

        init(_ session: TerminalSession, number: Int, currentID: UUID?) {
            target = Target(session)
            self.number = number
            title = session.tabTitle
            remote = session.kind.isRemote
            pinned = session.isTabPinned
            color = session.tabColor
            paneCount = session.panes.count
            available = session.canSwitchWithoutStarting
            current = session.id == currentID
        }

        var details: String {
            var parts = [remote ? "SSH" : "本机", "\(paneCount) 个分屏"]
            if pinned { parts.append("已固定") }
            if color != .none { parts.append(color.rawValue + "标记") }
            return parts.joined(separator: " · ")
        }
    }

    private(set) var query = ""
    private(set) var selection: Target?
    private var explicitSelection = false

    init(rows: [Row]) {
        selection = rows.first(where: \.current)?.target
    }

    private static func matches(_ title: String, query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || title.localizedCaseInsensitiveContains(term)
    }

    func filtered(_ rows: [Row]) -> [Row] {
        rows.filter { Self.matches($0.title, query: query) }
    }

    mutating func search(_ text: String, in rows: [Row]) {
        guard text != query else { return }
        query = text
        explicitSelection = false
        let matches = filtered(rows)
        if matches.count == 1 { selection = matches.first?.target }
        else if text.isEmpty { selection = matches.first(where: \.current)?.target }
        else { selection = nil }
    }

    mutating func highlight(_ target: Target) {
        selection = target
        explicitSelection = true
    }

    mutating func move(_ step: Int, in matches: [Row]) {
        guard !matches.isEmpty else { return }
        if let index = matches.firstIndex(where: { $0.target == selection }) {
            highlight(matches[min(matches.count - 1, max(0, index + step))].target)
        } else {
            highlight(matches[step < 0 ? matches.count - 1 : 0].target)
        }
    }

    func target(in matches: [Row]) -> Target? {
        // The highlighted tab may have closed or changed title. Never fall back
        // to a different row, even if it now happens to be the only match.
        guard explicitSelection || matches.count == 1,
              let row = matches.first(where: { $0.target == selection }), row.available else { return nil }
        return row.target
    }
}
