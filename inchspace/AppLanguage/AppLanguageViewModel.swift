import AppKit
import Combine
import UniformTypeIdentifiers

@MainActor
final class AppLanguageViewModel: ObservableObject {
    @Published var applications: [LanguageApplication] = []
    @Published var selections: Set<String> = []
    @Published var languageLookup: AppLanguageLookup?
    var selection: String? {
        get { selections.count == 1 ? selections.first : nil }
        set { selections = newValue.map { [$0] } ?? [] }
    }
    let batch = AppBatchOperation<String>()
    @Published var search = "" { didSet { reconcileSelection() } }
    @Published var filter: AppLanguageFilter = .all { didSet { reconcileSelection() } }
    @Published var selectedLanguage = ""
    @Published var savedLanguage = ""
    @Published private(set) var drafts: [String: String] = [:]
    @Published var isScanning = false
    @Published var isSaving = false
    @Published var isRestarting = false

    var isBusy: Bool { isSaving || isRestarting || batch.running }
    @Published var preferenceReadable = false
    @Published var warnings: [String] = []
    @Published var error: String?
    @Published var status: String?
    private var additionalURLs: [URL] = []
    private let service = AppLanguageService()

    var filteredApplications: [LanguageApplication] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return applications.filter {
            filter.includes($0) && (query.isEmpty
                || $0.name.localizedStandardContains(query)
                || ($0.bundleIdentifier?.localizedStandardContains(query) ?? false)
                || $0.url.path.localizedStandardContains(query))
        }
    }

    func reconcileSelection() {
        let visible = filteredApplications
        selections.formIntersection(visible.map(\.id))
    }

    var selectedApp: LanguageApplication? { applications.first { $0.id == selection } }

    func chooseDraft(_ language: String) {
        guard let selection, preferenceReadable else { return }
        selectedLanguage = language
        drafts[selection] = language == savedLanguage ? nil : language
    }

    func refresh() async {
        guard !isScanning, !isBusy else { return }
        isScanning = true
        let service = service
        let urls = additionalURLs
        let result = await Task.detached(priority: .userInitiated) {
            service.scan(additionalURLs: urls)
        }.value
        applications = result.applications
        warnings = result.warnings
        isScanning = false
        reconcileSelection()
        loadPreference()
    }

    func loadPreference() {
        status = nil
        selectedLanguage = ""
        savedLanguage = ""
        preferenceReadable = false
        guard let app = selectedApp, let identifier = app.bundleIdentifier else { return }
        do {
            savedLanguage = try service.overrideLanguages(for: identifier)?.first ?? ""
            selectedLanguage = drafts[app.id] ?? savedLanguage
            if selectedLanguage == savedLanguage { drafts[app.id] = nil }
            preferenceReadable = true
        } catch { self.error = error.localizedDescription }
    }

    func apply(_ language: String?, to apps: [LanguageApplication], completion: @escaping () -> Void = {}) {
        guard !isBusy, !isScanning else { return }
        let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        let service = service
        batch.run(ids: apps.map(\.id), title: language == nil ? "恢复跟随系统" : "设置应用语言", operation: { id in
            guard let app = byID[id] else { return }
            if let language, !app.languages.contains(language) { throw AppBatchSkip("\(app.name) · 未声明该语言") }
            do { try await Task.detached { try service.setLanguage(language, for: app) }.value }
            catch { throw SystemToolError(message: "\(app.name) · \(error.localizedDescription)") }
        }, completion: { [weak self] succeeded in
            self?.drafts = self?.drafts.filter { !succeeded.contains($0.key) } ?? [:]
            self?.selections.subtract(succeeded)
            self?.loadPreference()
            completion()
        })
    }

    func save(restart: Bool = false) async {
        guard let app = selectedApp, !isBusy, !isScanning, preferenceReadable else { return }
        isSaving = true
        status = nil
        let language = selectedLanguage.isEmpty ? nil : selectedLanguage
        let service = service
        do {
            try await Task.detached(priority: .userInitiated) { try service.setLanguage(language, for: app) }.value
            savedLanguage = language ?? ""
            drafts[app.id] = nil
            status = "已保存，重启后生效。"
            isSaving = false
            if restart { await restartApplication(app) }
        } catch { self.error = error.localizedDescription }
        isSaving = false
    }


    func restartSelectedApplication() async {
        guard let app = selectedApp, !isBusy, !isScanning else { return }
        await restartApplication(app)
    }

    private func restartApplication(_ app: LanguageApplication) async {
        isRestarting = true
        status = "正在重启…"
        defer { isRestarting = false }
        do {
            try await AppLanguageRestartService().restart(app)
            status = "已重新打开。"
        } catch {
            status = "语言设置已保留。"
            self.error = error.localizedDescription
        }
    }

    func addApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "添加应用"
        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            do {
                for url in panel.urls {
                    _ = try self.service.inspect(url)
                    self.additionalURLs.append(url)
                }
                Task { await self.refresh() }
            } catch { self.error = error.localizedDescription }
        }
    }
}
