import Foundation

/// An in-memory snapshot of the list that opened the language lookup.
/// Language codes stay identical to the ones used by the settings picker.
struct AppLanguageLookup: Identifiable {
    struct Language: Identifiable {
        let id: String
        let name: String
        let count: Int
    }

    let id = UUID()
    let applications: [LanguageApplication]
    let languages: [Language]
    private let visible: [LanguageApplication]
    private let selection: Set<String>
    private let query: String
    private let source: AppLanguageFilter

    var scopeTitle: String {
        selection.isEmpty ? "当前筛选的 \(applications.count) 个应用" : "已选的 \(applications.count) 个应用"
    }

    init?(model: AppLanguageViewModel) {
        guard !model.isBusy, !model.isScanning else { return nil }
        let visible = model.filteredApplications
        let selection = model.selections
        let scope = selection.isEmpty ? visible : visible.filter { selection.contains($0.id) }
        // A stale selection must never silently expand the scope to all visible apps.
        guard !scope.isEmpty, selection.isEmpty || Set(scope.map(\.id)) == selection else { return nil }
        self.visible = visible
        self.selection = selection
        query = model.search
        source = model.filter
        applications = scope

        var counts: [String: Int] = [:]
        for app in scope {
            for code in Set(app.languages) where !code.isEmpty { counts[code, default: 0] += 1 }
        }
        languages = counts.map { Language(id: $0.key, name: LanguageApplication.languageName($0.key), count: $0.value) }
            .sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
    }

    func matches(_ search: String) -> [Language] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return languages }
        return languages.filter { $0.id.localizedStandardContains(term) || $0.name.localizedStandardContains(term) }
    }

    func isCurrent(in model: AppLanguageViewModel) -> Bool {
        !model.isBusy && !model.isScanning && selection == model.selections && query == model.search
            && source == model.filter && visible == model.filteredApplications
    }
}

extension AppLanguageViewModel {
    func openLanguageLookup() {
        guard languageLookup == nil else { return }
        languageLookup = AppLanguageLookup(model: self)
    }

    func closeLanguageLookup(_ id: UUID) {
        guard languageLookup?.id == id else { return }
        languageLookup = nil
    }

    func selectDeclaringApps(_ code: String, in id: UUID) -> Bool {
        guard let lookup = languageLookup, lookup.id == id, lookup.isCurrent(in: self),
              lookup.languages.contains(where: { $0.id == code }) else { return false }
        let declaring = lookup.applications.filter { $0.languages.contains(code) }
        guard !declaring.isEmpty else { return false }
        // AppLanguageView observes selections and restores single-app drafts as usual.
        languageLookup = nil
        selections = Set(declaring.map(\.id))
        return true
    }
}
