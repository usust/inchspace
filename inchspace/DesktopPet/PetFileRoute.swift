import SwiftUI
import Combine

/// One in-memory handoff, published after the workspace has accepted the navigation.
/// The destination may already be on screen or may appear on the next SwiftUI update.
@MainActor
final class PetFileRoute: ObservableObject {
    static let shared = PetFileRoute()
    private struct Selection {
        let id = UUID()
        let url: URL
        let tool: SidebarDestination
    }
    @Published private var pending: Selection?

    static func prepare(_ url: URL, for tool: SidebarDestination) {
        let item = Selection(url: url, tool: tool)
        shared.pending = item
        Task {
            try? await Task.sleep(for: .seconds(30))
            if shared.pending?.id == item.id { shared.pending = nil }
        }
    }

    func id(for tool: SidebarDestination) -> UUID? { pending?.tool == tool ? pending?.id : nil }

    func take(_ tool: SidebarDestination) -> URL? {
        guard let value = pending, value.tool == tool else { return nil }
        pending = nil
        return value.url
    }
}

extension AppLanguageViewModel {
    func selectDroppedApp(_ url: URL) {
        guard !isBusy, selectedLanguage == savedLanguage else {
            error = "请先保存或取消当前语言设置。"
            return
        }
        do {
            let app = try AppLanguageService().inspect(url)
            if !applications.contains(where: { $0.id == app.id }) { applications.append(app) }
            search = ""
            filter = .all
            selection = app.id
            loadPreference()
        } catch { self.error = error.localizedDescription }
    }
}
