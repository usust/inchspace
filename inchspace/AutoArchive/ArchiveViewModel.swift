import AppKit
import SwiftUI
import Combine
import Foundation
import UniformTypeIdentifiers

enum ArchiveScreen: Equatable {
    case loading, onboarding, dashboard
}

enum ArchiveOnboardingStep: Int, CaseIterable {
    case welcome, folder, privacy
}

enum ArchiveActivity: Equatable {
    case idle
    case working(String)
    case failed(String)
}

/// Which rows of the file list are shown.
enum ArchiveEntryFilter: String, CaseIterable, Identifiable {
    case all, live, moved, renamed, unplaced, failed, skipped
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "全部"
        case .live: "本次"
        case .moved: "已移动"
        case .renamed: "已改名"
        case .unplaced: "未归位"
        case .failed: "失败"
        case .skipped: "已跳过"
        }
    }
}

/// One row of the file list: a file autopilot has looked at, live from this run or saved from an earlier one.
struct ArchiveFileEntry: Identifiable, Equatable {
    enum Change: Equatable {
        case none
        case renamed(from: String, to: String)
        case moved(from: String, to: String)
        case movedAndRenamed(fromFolder: String, toFolder: String, fromName: String, toName: String)
    }

    var id: String { path }
    /// Current path of the file (after any move).
    var path: String
    var status: ArchiveFileActivity.Status
    var detail: String?
    var record: ArchiveFileRecord?
    var updatedAt: Date
    /// True for files touched by the run in progress or the one just finished.
    var isLive: Bool
    /// Folder relative to the workspace; empty for the workspace itself.
    var folder: String

    var name: String { (path as NSString).lastPathComponent }
    var topic: String { record?.topic ?? "" }

    var change: Change {
        guard let record else { return .none }
        let renamed = record.wasRenamed
        let moved = record.previousFolder != nil && record.previousFolder != folder
        switch (moved, renamed) {
        case (true, true): return .movedAndRenamed(fromFolder: record.previousFolder ?? "", toFolder: folder, fromName: record.originalName, toName: record.name)
        case (true, false): return .moved(from: record.previousFolder ?? "", to: folder)
        case (false, true): return .renamed(from: record.originalName, to: record.name)
        case (false, false): return .none
        }
    }

    var isMoved: Bool { if case .none = change { return false }; if case .renamed = change { return false }; return true }
    var isRenamed: Bool { record?.wasRenamed == true }
}

/// How the files under one folder stand, counted over every file below it, for the folder's badge.
struct ArchiveFolderStats: Equatable {
    var processing = 0
    var waiting = 0
    var completed = 0
    var unplaced = 0
    var failed = 0
    var skipped = 0

    var total: Int { processing + waiting + completed + unplaced + failed + skipped }

    mutating func add(_ status: ArchiveFileActivity.Status) {
        switch status {
        case .processing: processing += 1
        case .queued: waiting += 1
        case .completed: completed += 1
        case .unplaced: unplaced += 1
        case .skipped: skipped += 1
        case .failed: failed += 1
        }
    }

    /// The one status a folder icon shows: work in progress first, then problems, then done.
    var headline: ArchiveFileActivity.Status? {
        if processing > 0 { return .processing }
        if failed > 0 { return .failed }
        if unplaced > 0 { return .unplaced }
        if waiting > 0 { return .queued }
        if skipped > 0 { return .skipped }
        return completed > 0 ? .completed : nil
    }

    var summary: String {
        var parts: [String] = []
        if processing > 0 { parts.append("\(processing) 个处理中") }
        if waiting > 0 { parts.append("\(waiting) 个等待") }
        if skipped > 0 { parts.append("\(skipped) 个已跳过") }
        if failed > 0 { parts.append("\(failed) 个失败") }
        if unplaced > 0 { parts.append("\(unplaced) 个未归位") }
        if completed > 0 { parts.append("\(completed) 个已整理") }
        return parts.joined(separator: " · ")
    }
}

/// One file or folder in the browser: what is on disk now, plus what autopilot knows about it.
struct ArchiveBrowserItem: Identifiable, Equatable {
    var id: String { path }
    var path: String
    var name: String
    var isDirectory: Bool
    var size: Int64?
    var modified: Date?
    /// Finder's "Kind" text, such as "MP3 音频".
    var kind: String
    var entry: ArchiveFileEntry?
    var stats: ArchiveFolderStats?
    var excluded = false
    /// Folder relative to the workspace, shown in search results where files come from many folders.
    var folder: String

    var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }
    /// The status the icon badge shows; nil for a file autopilot has not looked at yet.
    var status: ArchiveFileActivity.Status? { excluded ? .skipped : isDirectory ? stats?.headline : entry?.status }

    // Sort keys for the table columns.
    var sortSize: Int64 { isDirectory ? -1 : size ?? 0 }
    var sortModified: Date { modified ?? .distantPast }
    var sortKind: String { isDirectory ? "" : kind }
    var sortStatus: Int {
        switch status {
        case .processing: 0
        case .queued: 1
        case .failed, .skipped: 2
        case .unplaced: 3
        case .completed: 4
        case nil: 5
        }
    }
    var sortTopic: String { entry?.topic ?? "" }
}

enum ArchiveBrowserLayout: String {
    case list, icons
}

@MainActor
final class ArchiveViewModel: ObservableObject {
    static let shared = ArchiveViewModel()

    private enum Keys {
        static let consent = "archive.autopilot.aiConsent"
        static let consentWorkspace = "archive.autopilot.consentWorkspace"
        static let consentProvider = "archive.autopilot.consentProvider"
        static let onboarded = "archive.autopilot.onboarded"
        static let watching = "archive.autopilot.watching"
        static let layout = "archive.browser.layout"
    }

    @Published private(set) var state = ArchiveState() {
        didSet {
            workspaceRevision = UUID()
            batches = ArchiveBatchUndo.batches(in: state)
            rebuildEntries()
        }
    }
    private(set) var batches: [ArchiveBatchUndo] = []
    @Published private var activeBatchReview: ArchiveBatchUndoRequest?
    @Published private(set) var isReady = false
    @Published private(set) var loadError: String?
    @Published var onboardingStep: ArchiveOnboardingStep = .welcome
    @Published private(set) var activity: ArchiveActivity = .idle
    /// Live detail for the status card while a run is in progress.
    @Published private(set) var progress: ArchiveRunProgress?
    @Published private(set) var runStartedAt: Date?
    @Published private(set) var isWatching = false { didSet { workspaceRevision = UUID() } }
    @Published private(set) var lastSummary: ArchiveRunSummary?
    @Published private(set) var lastRunAt: Date?
    /// Files seen by recent runs, the ones still in flight first, then newest result first.
    @Published private(set) var fileActivity: [ArchiveFileActivity] = [] { didSet { rebuildEntries() } }
    /// Every file with a result, live ones first, newest first.
    @Published private(set) var entries: [ArchiveFileEntry] = []
    @Published var filter: ArchiveEntryFilter = .all
    @Published var searchText = ""
    @Published var selectedPaths: Set<String> = []
    var selectedPath: String? {
        get { selectedPaths.count == 1 ? selectedPaths.first : nil }
        set { selectedPaths = newValue.map { [$0] } ?? [] }
    }
    @Published var pendingAction: ArchiveBatchRequest?
    @Published private(set) var listingReady = false
    let batch = AppBatchOperation<String>()
    @Published private var editingFiles = false
    /// The folder the browser shows, relative to the workspace; empty for the workspace itself.
    @Published private(set) var browserFolder = ""
    /// What is in `browserFolder` right now, read from disk.
    @Published private(set) var browserItems: [ArchiveBrowserItem] = []
    @Published var browserLayout: ArchiveBrowserLayout = .list {
        didSet { defaults.set(browserLayout.rawValue, forKey: Keys.layout) }
    }
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// Every file with a result, by current path; `entries` is the same, ordered and capped for lists.
    private var entryIndex: [String: ArchiveFileEntry] = [:]
    /// Status counts for every folder that holds files with a result, by absolute path.
    private var folderStats: [String: ArchiveFolderStats] = [:]
    private var backStack: [String] = []
    private var forwardStack: [String] = []
    private var listingTask: Task<Void, Never>?

    private let defaults: UserDefaults
    private let planner: ArchiveStagePlanner?
    private var service: ArchiveService?
    private var settings: TerminalAISettings?
    private var settingsObserver: AnyCancellable?
    private var runTask: Task<Void, Never>? { didSet { workspaceRevision = UUID() } }
    @Published private(set) var changingWorkspace = false
    private(set) var workspaceScope: ArchiveWorkspaceScope?
    private(set) var workspaceRevision = UUID()
    private var rerunRequested = false
    private lazy var watcher = ArchiveFolderWatcher { [weak self] in self?.folderChanged() }

    init(defaults: UserDefaults = .standard, planner: ArchiveStagePlanner? = nil) {
        self.defaults = defaults
        self.planner = planner
        browserLayout = defaults.string(forKey: Keys.layout).flatMap(ArchiveBrowserLayout.init(rawValue:)) ?? .list
    }

    var workspace: ArchiveFolder? { state.configuration.folders.first { $0.role == .workspace } }
    var workspaceStats: ArchiveFolderStats { workspace.flatMap { folderStats[$0.url.path] } ?? ArchiveFolderStats() }
    var hasArchiveConsent: Bool {
        // Old builds stored a single flag. It cannot authorize today's folder or model.
        guard defaults.bool(forKey: Keys.consent), let workspace, let disclosure = archiveModelDisclosure else { return false }
        return defaults.string(forKey: Keys.consentWorkspace) == workspace.id.uuidString &&
            defaults.string(forKey: Keys.consentProvider) == disclosure
    }
    var canOrganize: Bool { hasArchiveConsent && workspaceScope != nil && isModelConfigured }
    var canCancelRun: Bool { runTask?.isCancelled == false }
    var isReviewingBatch: Bool { activeBatchReview != nil }
    var canInspectWorkspace: Bool { !isReviewingBatch && workspaceIsIdle }
    private var workspaceIsIdle: Bool {
        if case .working = activity { return false }
        return isReady && !changingWorkspace && !isRunning && !editingFiles && !batch.running && pendingAction == nil
    }
    /// Display the actual destination without touching Keychain. The planner reads the key only on launch.
    var archiveProvider: TerminalAIProviderProfile? {
        guard let settings, var profile = settings.providerProfiles.first(where: { $0.id == settings.activeProviderID }),
              profile.configuration == settings.configuration, let configuration = try? settings.configuration.validated() else { return nil }
        profile.configuration = configuration
        return profile
    }

    // Keep the native onboarding page and the chat confirmation explicit about the same data and service.
    static let dataNotice = "自动归档可能把目录结构、相对路径、文件名、元数据（如作者、访达注释和下载来源）、内容关键词和整理偏好发送给默认模型。"
    static let changesNotice = "归档可能移动或重命名工作区内的文件和文件夹、合并目录、新建目录或移除空目录。可从检查器的整理记录撤销，文件已更改或原位置被占用时无法自动恢复。"
    var archiveModelDisclosure: String? {
        guard let provider = archiveProvider, let url = try? ArchiveAIClient.endpoint(for: provider.configuration) else { return nil }
        return "归档服务 · \(url.absoluteString)\n归档模型 · \(provider.name) · \(provider.configuration.model)"
    }

    var isOnboarded: Bool { defaults.bool(forKey: Keys.onboarded) || defaults.bool(forKey: Keys.consent) }
    var isRunning: Bool { runTask != nil }

    var screen: ArchiveScreen {
        guard isReady else { return .loading }
        return workspace != nil && isOnboarded ? .dashboard : .onboarding
    }

    /// Organizing is done by the model only; without a working connection nothing starts.
    var isModelConfigured: Bool {
        // Settings already checked the selected provider. Rendering the browser and its
        // progress should not read the keychain on each update. Local services can be keyless.
        guard let settings else { return false }
        return archiveModelDisclosure != nil && settings.keychainError == nil
    }

    var modelName: String? { try? settings?.configuration.validated().model }

    func attach(settings: TerminalAISettings) {
        guard self.settings !== settings else { return }
        self.settings = settings
        settingsObserver = settings.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if !self.hasArchiveConsent, self.isWatching || self.isRunning {
                    self.setWatching(false)
                    self.cancelRun()
                }
                self.objectWillChange.send()
            }
        }
    }

    // MARK: Lifecycle

    func bootstrap(service suppliedService: ArchiveService? = nil) async {
        guard !isReady else { return }
        loadError = nil
        do {
            let service: ArchiveService
            if let suppliedService { service = suppliedService }
            else { service = try await Task.detached(priority: .utility) { try ArchiveService() }.value }
            self.service = service
            try await service.recoverAIDirectories()
            if !(await service.snapshot()).operations.isEmpty { try await service.recover() }
            state = await service.snapshot()
            if workspace != nil { workspaceScope = try? await service.workspaceScope() }
            isReady = true
            scheduleListing(immediately: true)
            if workspace != nil, !isOnboarded { onboardingStep = .privacy }
            if screen == .dashboard, canOrganize, defaults.bool(forKey: Keys.watching) {
                startWatching()
                if isWatching { organize() }
            }
        } catch { loadError = error.localizedDescription }
    }

    // MARK: Onboarding

    func advanceOnboarding() {
        if let next = ArchiveOnboardingStep(rawValue: onboardingStep.rawValue + 1) { onboardingStep = next }
    }

    func chooseFolder() {
        guard canInspectWorkspace else { return }
        let panel = NSOpenPanel()
        panel.title = "选择要整理的文件夹"
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let disclosure = isModelConfigured ? archiveModelDisclosure : nil
        var watching = false
        if screen == .dashboard, let workspace {
            let alert = NSAlert()
            alert.messageText = "更换归档文件夹？"
            alert.informativeText = "当前目录 · \(workspace.url.path)\n新目录 · \(selected.path)\n\n仅更换会暂停监视，保留文件类型、大小和名称规则。原目录的排除路径不会迁移。" +
                (disclosure.map { "\n\n选择持续监视会立即整理新目录。\n\($0)\n\(Self.dataNotice)\n\(Self.changesNotice)" } ?? "")
            alert.addButton(withTitle: "仅更换，暂停监视")
            alert.addButton(withTitle: "取消")
            if disclosure != nil { alert.addButton(withTitle: "同意并持续监视") }
            let response = alert.runModal()
            guard response == .alertFirstButtonReturn || response == .alertThirdButtonReturn else { return }
            watching = response == .alertThirdButtonReturn
        }
        let approved = watching ? disclosure : nil
        Task { await adopt(selected, monitoringWith: approved) }
    }

    func adopt(_ selected: URL, monitoringWith disclosure: String? = nil) async {
        guard canInspectWorkspace, let service else { return }
        changingWorkspace = true
        var candidate: ArchiveFolderWatcher?
        defer { candidate?.stop(); changingWorkspace = false }
        do {
            let started = selected.startAccessingSecurityScopedResource()
            defer { if started { selected.stopAccessingSecurityScopedResource() } }
            let url = try ArchiveFileSystem.physicalFolder(selected)
            let bookmark = try SecurityScopedBookmarkService.makeWritableBookmark(for: url)
            // Autopilot owns the folder: it may add subfolders and clear the ones it empties.
            var folder = ArchiveFolder(role: .workspace, url: url, bookmark: bookmark,
                                       directoryPermission: ArchiveDirectoryPermission(canCreate: true, canRemoveEmpty: true))
            if let workspace, url.path == workspace.url.path,
               let previous = workspaceScope, try ArchiveDirectoryFileSystem.identity(url) == previous.identity {
                folder.id = workspace.id // Keep the directory undo history when refreshing the same grant.
            }
            var configuration = ArchiveConfiguration(folders: [folder], exclusionRules: state.configuration.exclusionRules)
            if url.path == workspace?.url.path { configuration.folders += state.configuration.folders.filter { $0.role == .excluded } }
            let scope = try ArchiveWorkspaceScope(configuration)
            if let disclosure {
                guard disclosure == archiveModelDisclosure, isModelConfigured else { throw ArchiveError("模型设置已变化，请重新确认。") }
                candidate = ArchiveFolderWatcher { [weak self] in self?.folderChanged() }
                guard candidate?.start(url: url) == true else { throw ArchiveError("无法监视新目录，已保留原来的设置。") }
            }
            // Keep the existing stream and its security scope live until the replacement is durable.
            try await service.configure(configuration)
            stopWatching()
            let dashboard = isOnboarded
            saveConsent(authorized: false, watching: false)
            defaults.set(dashboard, forKey: Keys.onboarded)
            fileActivity = []
            selectedPath = nil
            backStack = []
            forwardStack = []
            filter = .all
            searchText = ""
            state = await service.snapshot()
            workspaceScope = scope
            navigate(to: "")
            activity = .idle
            lastSummary = nil
            lastRunAt = nil
            if !dashboard { onboardingStep = .privacy }
            if let replacement = candidate, disclosure == archiveModelDisclosure, isModelConfigured {
                watcher = replacement
                candidate = nil
                isWatching = true
                saveConsent(authorized: true, watching: true)
                changingWorkspace = false
                organize()
            } else if disclosure != nil {
                activity = .failed("目录已更换，模型设置在确认后发生变化。已暂停监视，请核对后重新授权。")
            }
        } catch { activity = .failed(error.localizedDescription) }
    }

    private func saveConsent(authorized: Bool, watching: Bool) {
        defaults.set(authorized, forKey: Keys.consent)
        defaults.set(authorized ? workspace?.id.uuidString : nil, forKey: Keys.consentWorkspace)
        defaults.set(authorized ? archiveModelDisclosure : nil, forKey: Keys.consentProvider)
        defaults.set(watching, forKey: Keys.watching)
        workspaceRevision = UUID()
        objectWillChange.send()
    }

    func browseOnly() {
        stopWatching()
        saveConsent(authorized: false, watching: false)
        defaults.set(true, forKey: Keys.onboarded)
    }

    func finishOnboarding(watching: Bool = true) {
        guard !isReady || canInspectWorkspace else { return }
        guard canInspectWorkspace, workspaceScope != nil, isModelConfigured else { browseOnly(); return }
        defaults.set(true, forKey: Keys.onboarded)
        saveConsent(authorized: true, watching: watching)
        if watching { startWatching() } else { stopWatching() }
        if !watching || isWatching { organize() }
    }

    func updateExclusions(directories: [URL], rules: ArchiveExclusionRules) async throws {
        guard canInspectWorkspace, let root = workspace?.url, let service else { throw ArchiveError("请等待当前操作完成再修改排除规则。") }
        changingWorkspace = true
        defer { changingWorkspace = false }
        var configuration = state.configuration
        configuration.folders = configuration.authorizedFolders
        for directory in directories {
            let url = directory
            guard url.isFileURL, url.path != root.path, ArchiveFileSystem.contains(url, in: root),
                  !url.pathComponents.contains(".."), !ArchiveFileSystem.exists(url) || (try? ArchiveFileSystem.physicalFolder(url).path) == url.path else { throw ArchiveError("请选择整理目录内的普通子文件夹。") }
            configuration.folders.append(ArchiveFolder(role: .excluded, url: url))
        }
        configuration.exclusionRules = rules.count == 0 ? nil : rules
        try await service.configure(configuration)
        state = await service.snapshot()
        workspaceScope = try? await service.workspaceScope()
        if workspaceScope == nil { setWatching(false) }
        fileActivity.removeAll { configuration.excludesFile(URL(fileURLWithPath: $0.record?.path ?? $0.path), size: $0.record?.size) }
        scheduleListing(immediately: true)
    }

    // MARK: Running

    private func configuredAutopilot(_ service: ArchiveService) throws -> ArchiveAutopilot {
        guard hasArchiveConsent, workspaceScope != nil, archiveModelDisclosure != nil else { throw ArchiveError("请先确认整理目录和 AI 授权。") }
        guard let settings, let configuration = try? settings.configuration.validated(), let key = try? settings.apiKey(for: configuration.baseURL) else {
            throw ArchiveNeedsReview("请先在模型设置中配置可用的模型。")
        }
        let tuning = ArchiveAITuning.tuning(for: configuration)
        let planner = self.planner ?? ArchiveStagePlanner.ai(configuration: configuration, apiKey: key, tuning: tuning) { [weak self] received in
            // Chunks arrive far faster than the eye can follow; publish roughly 20 characters at a time.
            guard let current = self?.progress?.receivedCharacters, received < current || received - current >= 20 else { return }
            self?.progress?.receivedCharacters = received
        }
        var autopilot = ArchiveAutopilot(service: service, planner: planner)
        autopilot.batchSize = tuning.batchSize
        autopilot.reviewBatch = tuning.reviewBatch
        autopilot.keywordLimit = tuning.keywordLimit
        autopilot.siblingLimit = tuning.siblingLimit
        autopilot.cooldown = .milliseconds(Int(tuning.cooldown * 1_000))
        autopilot.sortsByType = true
        autopilot.candidateLimit = tuning.candidateLimit
        autopilot.report = { [weak self] updates in self?.record(updates) }
        return autopilot
    }

    func organize() {
        guard !isReviewingBatch, !batch.running, !editingFiles, !changingWorkspace, hasArchiveConsent, workspaceScope != nil else { return }
        guard runTask == nil, let service else { rerunRequested = runTask != nil; return }
        guard let autopilot = try? configuredAutopilot(service) else { objectWillChange.send(); return }
        beginRun(autopilot)
    }

    func previewWorkspace(_ scope: ArchiveWorkspaceScope) async throws -> ArchiveWorkspacePreview {
        guard canInspectWorkspace, hasArchiveConsent, workspaceScope == scope, let service else { throw ArchiveError("归档工作区不可用。") }
        return try await service.previewWorkspace(scope)
    }

    func isCurrentWorkspace(_ scope: ArchiveWorkspaceScope) async -> Bool {
        guard let service, workspaceScope == scope else { return false }
        return (try? await service.workspaceScope(matching: scope)) == scope
    }

    /// Launch only the approved pass. Do not enable watching, clear settled files or queue a second pass.
    func organizeOnce(_ scope: ArchiveWorkspaceScope) throws {
        guard canInspectWorkspace, hasArchiveConsent, workspaceScope == scope, let service else {
            throw ArchiveError("归档工作区不可用。")
        }
        beginRun(try configuredAutopilot(service), scope: scope)
    }

    private func beginRun(_ autopilot: ArchiveAutopilot, scope: ArchiveWorkspaceScope? = nil) {
        guard let approvedScope = scope ?? workspaceScope else { return }
        progress = ArchiveRunProgress()
        runStartedAt = Date()
        activity = .working(title(for: ArchiveRunProgress()))
        // Utility priority: the model and the disk get their breathing room, the UI stays first.
        runTask = Task(priority: .utility) { [weak self] in
            var failure: String?
            var summary: ArchiveRunSummary?
            do {
                summary = try await ArchiveWorkspaceScope.$current.withValue(approvedScope) {
                    try Task.checkCancellation()
                    return try await autopilot.run { progress in
                        guard let self else { return }
                        self.progress = progress
                        self.activity = .working(self.title(for: progress))
                    }
                }
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch { failure = error.localizedDescription }
            await self?.finishRun(summary: summary, failure: failure, singlePass: scope != nil)
        }
    }

    private static let fileActivityLimit = 300
    private static let entryLimit = 600

    private func record(_ updates: [ArchiveFileActivity]) {
        guard !updates.isEmpty else { return }
        let changed = Set(updates.map(\.path))
        var merged = fileActivity.filter { !changed.contains($0.path) } + updates
        merged.sort { lhs, rhs in
            let left = lhs.status == .processing, right = rhs.status == .processing
            return left != right ? left : lhs.updatedAt > rhs.updatedAt
        }
        fileActivity = Array(merged.prefix(Self.fileActivityLimit))
    }

    func clearFileActivity() { fileActivity.removeAll { $0.status != .processing } }

    /// Counts for the status strip: what this run has done so far.
    var liveCounts: (completed: Int, unplaced: Int, failed: Int, waiting: Int) {
        var counts = (completed: 0, unplaced: 0, failed: 0, waiting: 0)
        for item in fileActivity {
            switch item.status {
            case .completed: counts.completed += 1
            case .unplaced: counts.unplaced += 1
            case .skipped: break
            case .failed: counts.failed += 1
            case .queued, .processing: counts.waiting += 1
            }
        }
        return counts
    }

    // MARK: File list

    private func rebuildEntries() {
        let root = workspace?.url.path ?? ""
        func relativeFolder(_ path: String) -> String {
            let folder = (path as NSString).deletingLastPathComponent
            guard !root.isEmpty, folder.hasPrefix(root) else { return folder }
            return String(folder.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        var byPath: [String: ArchiveFileEntry] = [:]
        for (path, record) in state.files ?? [:] {
            guard path.hasPrefix(root + "/"), !state.configuration.excludesFile(URL(fileURLWithPath: path), size: record.size) else { continue }
            let status: ArchiveFileActivity.Status = switch record.resolution ?? .organized {
            case .organized: .completed
            case .unplaced: .unplaced
            case .unrecognized: .skipped
            }
            byPath[path] = ArchiveFileEntry(path: path, status: status, detail: nil, record: record,
                                            updatedAt: record.processedAt, isLive: false, folder: relativeFolder(path))
        }
        for item in fileActivity {
            // A live item is keyed by where the file was when the run picked it up; a saved result knows where it went.
            let path = item.record?.path ?? item.path
            if path != item.path { byPath.removeValue(forKey: item.path) }
            var entry = byPath[path] ?? ArchiveFileEntry(path: path, status: item.status, detail: item.detail, record: nil,
                                                          updatedAt: item.updatedAt, isLive: true, folder: relativeFolder(path))
            entry.status = item.status
            entry.detail = item.detail
            entry.updatedAt = max(entry.updatedAt, item.updatedAt)
            entry.isLive = true
            if let record = item.record { entry.record = record }
            byPath[path] = entry
        }
        var list = Array(byPath.values)
        list.sort { lhs, rhs in
            let left = lhs.status == .processing, right = rhs.status == .processing
            if left != right { return left }
            if lhs.isLive != rhs.isLive { return lhs.isLive }
            return lhs.updatedAt != rhs.updatedAt ? lhs.updatedAt > rhs.updatedAt : lhs.path < rhs.path
        }
        entries = Array(list.prefix(Self.entryLimit))
        entryIndex = byPath
        var stats: [String: ArchiveFolderStats] = [:]
        if !root.isEmpty {
            for entry in byPath.values where entry.path.hasPrefix(root + "/") {
                var folder = (entry.path as NSString).deletingLastPathComponent
                while folder.count >= root.count {
                    stats[folder, default: ArchiveFolderStats()].add(entry.status)
                    if folder == root { break }
                    folder = (folder as NSString).deletingLastPathComponent
                }
            }
        }
        folderStats = stats
        if let selectedPath, byPath[selectedPath] == nil, !ArchiveFileSystem.exists(URL(fileURLWithPath: selectedPath)) {
            // The selected file moved: follow it to its new path when the record went along.
            self.selectedPath = list.first { $0.record?.originalName == (selectedPath as NSString).lastPathComponent && $0.isLive }?.path
        }
        scheduleListing()
    }

    var filteredEntries: [ArchiveFileEntry] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            switch filter {
            case .all: break
            case .live: guard entry.isLive else { return false }
            case .moved: guard entry.isMoved else { return false }
            case .renamed: guard entry.isRenamed else { return false }
            case .unplaced: guard entry.status == .unplaced else { return false }
            case .failed: guard entry.status == .failed else { return false }
            case .skipped: guard entry.status == .skipped else { return false }
            }
            guard !needle.isEmpty else { return true }
            return entry.name.lowercased().contains(needle) || entry.folder.lowercased().contains(needle)
                || entry.topic.lowercased().contains(needle) || (entry.record?.summary ?? "").lowercased().contains(needle)
                || (entry.record?.originalName ?? "").lowercased().contains(needle)
        }
    }

    var selectedEntry: ArchiveFileEntry? { selectedPath.flatMap { entryIndex[$0] } }

    /// The selected file or folder as the browser shows it, also when autopilot has no result for it.
    var selectedItem: ArchiveBrowserItem? {
        guard let selectedPath else { return nil }
        return browserItems.first { $0.path == selectedPath } ?? entryIndex[selectedPath].map(item(for:))
    }

    // MARK: Browser

    /// True while the browser shows one folder; a filter or a search lists matching files from everywhere.
    var isBrowsing: Bool { filter == .all && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Search and filter results as browser rows.
    var visibleItems: [ArchiveBrowserItem] { isBrowsing ? browserItems : resultItems }
    var selectedItems: [ArchiveBrowserItem] { visibleItems.filter { selectedPaths.contains($0.path) } }
    var resultItems: [ArchiveBrowserItem] { filteredEntries.map(item(for:)) }

    /// The folder's path from the workspace down, for the path bar: (name, relative path).
    var browserTrail: [(name: String, folder: String)] {
        var trail = [(name: workspace?.url.lastPathComponent ?? "整理目录", folder: "")]
        var path = ""
        for component in browserFolder.split(separator: "/") {
            path = path.isEmpty ? String(component) : path + "/" + component
            trail.append((String(component), path))
        }
        return trail
    }

    /// Status counts for the folder on screen.
    var browserFolderStats: ArchiveFolderStats? { browserFolderURL.flatMap { folderStats[$0.path] } }
    var isBrowsingExcludedFolder: Bool {
        isBrowsing && browserFolderURL.map(state.configuration.excludesLocation) == true
    }

    private var browserFolderURL: URL? {
        guard let root = workspace?.url else { return nil }
        return browserFolder.isEmpty ? root : root.appendingPathComponent(browserFolder, isDirectory: true)
    }

    func open(_ item: ArchiveBrowserItem) {
        if item.isDirectory, let root = workspace?.url.path, item.path.hasPrefix(root) {
            filter = .all
            searchText = ""
            showFolder(String(item.path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        } else {
            NSWorkspace.shared.open(item.url)
        }
    }

    func showFolder(_ folder: String) {
        guard folder != browserFolder else { return }
        backStack.append(browserFolder)
        forwardStack.removeAll()
        navigate(to: folder)
    }

    func goBack() {
        guard let folder = backStack.popLast() else { return }
        forwardStack.append(browserFolder)
        navigate(to: folder)
    }

    func goForward() {
        guard let folder = forwardStack.popLast() else { return }
        backStack.append(browserFolder)
        navigate(to: folder)
    }

    func goUp() {
        guard !browserFolder.isEmpty else { return }
        showFolder((browserFolder as NSString).deletingLastPathComponent)
    }

    /// Shows the folder holding a file and selects the file, from a search result.
    func showInBrowser(_ item: ArchiveBrowserItem) {
        filter = .all
        searchText = ""
        showFolder(item.folder)
        selectedPath = item.path
    }

    private func navigate(to folder: String) {
        browserFolder = folder
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
        selectedPath = nil
        listingReady = false
        browserItems = []
        scheduleListing(immediately: true)
    }

    /// Reads the folder again shortly after results change; a run reports many files a second, and one read
    /// covers them all.
    private func scheduleListing(immediately: Bool = false) {
        guard let url = browserFolderURL else { return }
        listingTask?.cancel()
        listingTask = Task { [weak self] in
            if !immediately { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            guard let scope = self?.workspaceScope else {
                self?.browserItems = []
                self?.listingReady = true
                return
            }
            let listing = await Task.detached(priority: .userInitiated) { Self.list(url, scope: scope) }.value
            guard !Task.isCancelled, let self, self.workspaceScope == scope else { return }
            guard let listing else {
                // The folder is gone (moved or merged by the run): fall back to the nearest one that exists.
                if !self.browserFolder.isEmpty { self.navigate(to: (self.browserFolder as NSString).deletingLastPathComponent) }
                else {
                    self.browserItems = []
                    self.listingReady = true
                    self.activity = .failed("无法读取归档目录，请检查访问权限并重新选择文件夹。")
                    self.stopWatching()
                    self.cancelRun()
                    self.workspaceScope = nil
                }
                return
            }
            let items = listing.map { raw in
                var item = raw
                item.folder = self.browserFolder
                if !item.excluded {
                    if item.isDirectory { item.stats = self.folderStats[item.path] } else { item.entry = self.entryIndex[item.path] }
                }
                return item
            }
            if items != self.browserItems { self.browserItems = items }
            self.listingReady = true
        }
    }

    nonisolated static func list(_ url: URL, scope: ArchiveWorkspaceScope) -> [ArchiveBrowserItem]? {
        guard let root = scope.configuration.authorizedFolders.first,
              let bookmark = root.bookmark, let resolved = try? SecurityScopedBookmarkService.resolve(bookmark),
              resolved.path == root.url.path, ArchiveFileSystem.contains(url, in: root.url) else { return nil }
        let started = resolved.startAccessingSecurityScopedResource()
        defer { if started { resolved.stopAccessingSecurityScopedResource() } }
        guard (try? scope.checkDirectory()) != nil, (try? ArchiveDirectoryFileSystem.identity(url)) != nil else { return nil }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey]
        guard let contents = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                                          options: [.skipsHiddenFiles]) else { return nil }
        return contents.compactMap { child in
            guard let values = try? child.resourceValues(forKeys: Set(keys)) else { return nil }
            let isDirectory = values.isDirectory == true && values.isPackage != true
            let size = values.fileSize.map(Int64.init)
            let excluded = isDirectory ? scope.configuration.excludesLocation(child) : scope.configuration.excludesFile(child, size: size)
            return ArchiveBrowserItem(path: child.path, name: child.lastPathComponent, isDirectory: isDirectory,
                                      size: size, modified: values.contentModificationDate,
                                      kind: values.localizedTypeDescription ?? (isDirectory ? "文件夹" : "文稿"), excluded: excluded, folder: "")
        }
    }

    private func item(for entry: ArchiveFileEntry) -> ArchiveBrowserItem {
        let url = URL(fileURLWithPath: entry.path)
        let kind = (try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription)
            ?? UTType(filenameExtension: url.pathExtension)?.localizedDescription ?? "文稿"
        return ArchiveBrowserItem(path: entry.path, name: entry.name, isDirectory: false, size: entry.record?.size,
                                  modified: entry.record?.modifiedAt, kind: kind, entry: entry, folder: entry.folder)
    }

    /// The journal entry that moved the file, while it can still be undone.
    func undoableOperation(for entry: ArchiveFileEntry) -> ArchiveOperation? {
        guard let id = entry.record?.operationID else { return nil }
        return state.operations.first { $0.id == id && $0.status == .complete && $0.destination.path == entry.path }
    }

    func fileExists(_ entry: ArchiveFileEntry) -> Bool { ArchiveFileSystem.exists(URL(fileURLWithPath: entry.path)) }

    private func title(for progress: ArchiveRunProgress) -> String {
        switch progress.phase {
        case .scanning: progress.round == 0 ? "正在查看文件…" : "正在重新扫描文件夹…"
        case .waitingForStableFiles: "等待 \(progress.remainingFiles) 个新文件写入完成…"
        case .auditing: "正在按目录规范审计文件夹…"
        case .restructuring: "正在规范文件夹结构…"
        case .checking: "正在做一致性自检…"
        case .reviewing: progress.batchFiles > 1 ? "正在识别 \(progress.batchFiles) 个文件…" : "正在查看「\(progress.directory)」…"
        case .grouping: "正在为「\(progress.directory)」中的 \(progress.batchFiles) 个文件归类…"
        case .nesting: "正在梳理「\(progress.directory)」的文件夹层级…"
        case .applying: "正在应用更改…"
        }
    }

    /// Secondary line under the title: where this run stands and whether the model is talking.
    var progressDetail: String? {
        guard let progress, case .working = activity else { return nil }
        var parts: [String] = []
        if progress.round > 0 { parts.append("第 \(progress.round) 轮") }
        if progress.totalFiles > 0 { parts.append("已处理 \(progress.processedFiles)/\(progress.totalFiles) 个文件") }
        if [.auditing, .reviewing, .grouping, .nesting].contains(progress.phase) {
            parts.append(progress.receivedCharacters > 0 ? "模型已回复 \(progress.receivedCharacters) 字" : "等待模型回复")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func finishRun(summary: ArchiveRunSummary?, failure: String?, singlePass: Bool) async {
        progress = nil
        runStartedAt = nil
        if let service { state = await service.snapshot() }
        runTask = nil
        if let failure {
            activity = .failed(failure)
            rerunRequested = false
            if !Task.isCancelled { notifyArchiveEnded(summary: nil) }
            return
        }
        activity = .idle
        if let summary {
            lastRunAt = Date()
            lastSummary = summary.isEmpty ? lastSummary : summary
            if !Task.isCancelled, !summary.isEmpty { notifyArchiveEnded(summary: summary) }
            if summary.hasMore && !singlePass && !Task.isCancelled { organize(); return }
        }
        if Task.isCancelled { rerunRequested = false }
        if rerunRequested, isWatching {
            rerunRequested = false
            organize()
        }
    }

    func cancelRun() { runTask?.cancel() }

    func folderChanged() {
        guard isWatching else { return }
        if isReviewingBatch {
            // Keep monitoring without mutating the workspace under the review sheet.
            // An event invalidates the confirmation and queues just one fresh pass.
            guard !rerunRequested else { return }
            objectWillChange.send()
            workspaceRevision = UUID()
            rerunRequested = true
        } else if runTask != nil {
            rerunRequested = true
        } else {
            organize()
        }
    }

    func setWatching(_ enabled: Bool) {
        if enabled && (!canOrganize || !canInspectWorkspace) { return }
        defaults.set(enabled, forKey: Keys.watching)
        if enabled { startWatching(); if isWatching { organize() } } else { stopWatching() }
    }

    private func startWatching() {
        guard hasArchiveConsent, workspaceScope != nil, let workspace else { return }
        let resolved = workspace.bookmark.flatMap { try? SecurityScopedBookmarkService.resolve($0) }
        isWatching = resolved.map { $0.path == workspace.url.path && watcher.start(url: $0) } ?? false
        if !isWatching { activity = .failed("无法监视此文件夹，请重新选择目录。") }
    }

    private func stopWatching() {
        rerunRequested = false
        watcher.stop()
        isWatching = false
    }

    // MARK: Undo and reset

    func reviewBatch(_ batch: ArchiveBatchUndo) -> ArchiveBatchUndoRequest? {
        guard canInspectWorkspace, let scope = workspaceScope, scope.configuration == state.configuration,
              batch.issue == nil, !batch.actions.isEmpty, batches.contains(batch) else { return nil }
        let request = ArchiveBatchUndoRequest(batch: batch, scope: scope, revision: workspaceRevision)
        activeBatchReview = request
        return request
    }

    func canConfirmBatch(_ request: ArchiveBatchUndoRequest) -> Bool {
        activeBatchReview == request && workspaceIsIdle && workspaceRevision == request.revision &&
        workspaceScope == request.scope && batches.contains(request.batch)
    }

    func cancelBatchReview(_ request: ArchiveBatchUndoRequest) {
        guard activeBatchReview?.id == request.id else { return }
        activeBatchReview = nil
        guard rerunRequested else { return }
        rerunRequested = false
        if isWatching, workspaceScope == request.scope, canOrganize, canInspectWorkspace { organize() }
    }

    func confirmBatch(_ request: ArchiveBatchUndoRequest) async {
        guard canConfirmBatch(request), let service, !Task.isCancelled else {
            cancelBatchReview(request)
            return
        }
        // Consume the confirmation and reserve the workspace before the first actor hop.
        editingFiles = true
        activeBatchReview = nil
        let wasWatching = isWatching
        if wasWatching { stopWatching() }
        activity = .working("正在撤销这批整理…")
        defer {
            editingFiles = false
            if wasWatching, defaults.bool(forKey: Keys.watching), workspaceScope == request.scope, canOrganize {
                let outcome = activity
                startWatching()
                if !isWatching, case .failed(let undoError) = outcome, case .failed(let watchError) = activity {
                    activity = .failed(undoError + "\n" + watchError)
                }
            }
        }
        let (completed, failure) = await service.undoReviewedBatch(request)
        let latest = await service.snapshot()
        guard latest.configuration == request.scope.configuration, workspaceScope == request.scope,
              await isCurrentWorkspace(request.scope) else {
            workspaceScope = nil
            activity = .failed("整理目录或授权已变化，请重新选择文件夹并核对整理记录。")
            return
        }
        if !completed.isEmpty { fileActivity.removeAll { item in completed.contains { $0.affects(item) } } }
        state = latest
        if let failure {
            let detail = completed.isEmpty ? "" : "已撤销 \(completed.count) 项，已完成的更改会保留。"
            activity = .failed("已停止撤销。\(detail)\(failure)")
        } else {
            activity = .idle
        }
    }

    /// Puts one file back where it was, leaving the rest of its batch alone.
    func undoFile(_ entry: ArchiveFileEntry) async {
        guard canInspectWorkspace, let operation = undoableOperation(for: entry) else { return }
        do { try await changeFile(.undo, path: entry.path); selectedPath = operation.source.path }
        catch { activity = .failed(error.localizedDescription) }
    }

    func request(_ action: ArchiveBatchAction, paths: Set<String>) {
        let rows = visibleItems.filter { paths.contains($0.path) }
        guard !rows.isEmpty, canInspectWorkspace else { return }
        pendingAction = ArchiveBatchRequest(action: action, rows: rows)
    }

    func apply(_ request: ArchiveBatchRequest) {
        guard !isReviewingBatch, !editingFiles, !changingWorkspace, !isRunning else { return }
        batch.run(ids: request.rows.map(\.path), title: request.action.title, operation: { path in
            try await self.changeFile(request.action, path: path)
        }, completion: { self.selectedPaths.subtract($0) })
    }

    private func changeFile(_ action: ArchiveBatchAction, path: String) async throws {
        guard !isReviewingBatch, !editingFiles, !changingWorkspace, !isRunning, let service else { throw ArchiveNeedsReview("归档服务忙碌，请稍后重试。") }
        let wasWatching = isWatching
        editingFiles = true
        stopWatching()
        defer { editingFiles = false; if wasWatching { startWatching() } }
        do {
            switch action {
            case .undo:
                guard let entry = entryIndex[path], let operation = undoableOperation(for: entry) else { throw AppBatchSkip("\((path as NSString).lastPathComponent) · 没有可撤销的移动") }
                try await ArchiveWorkspaceScope.$current.withValue(workspaceScope) { try await service.undoAndSettle(operation) }
                fileActivity.removeAll { ($0.record?.path ?? $0.path) == path || $0.path == operation.source.path }
            case .retry:
                guard entryIndex[path]?.status == .failed else { throw AppBatchSkip("\((path as NSString).lastPathComponent) · 不是失败项") }
                let autopilot = try configuredAutopilot(service)
                try await ArchiveWorkspaceScope.$current.withValue(workspaceScope) { try await autopilot.retryFile(path) }
                guard let updated = fileActivity.first(where: { $0.path == path }), [.completed, .skipped, .unplaced].contains(updated.status) else {
                    throw ArchiveNeedsReview("文件发生变化，请检查后重试。")
                }
            case .skip:
                let url = URL(fileURLWithPath: path)
                guard let item = visibleItems.first(where: { $0.path == path }), !item.isDirectory, item.status != .completed, item.status != .skipped else { throw AppBatchSkip("\(url.lastPathComponent) · 当前状态不能跳过") }
                try await service.skipFile(url)
                record([ArchiveFileActivity(path: path, status: .skipped, detail: "已标记跳过")])
            }
            state = await service.snapshot()
        } catch { state = await service.snapshot(); throw error }
    }

    func reorganizeEverything() async {
        guard canInspectWorkspace, canOrganize, let service else { return }
        do {
            editingFiles = true
            try await service.clearSettled()
            fileActivity = []
            selectedPath = nil
            state = await service.snapshot()
            editingFiles = false
            organize()
        } catch { editingFiles = false; activity = .failed(error.localizedDescription) }
    }

    func dismissFailure() { if case .failed = activity { activity = .idle } }

    // MARK: Convention

    /// The preference as the user wrote it, or the default text when there is none.
    var preference: String { state.preference ?? ArchiveConvention.defaultPreference }
    var convention: ArchiveConvention { state.convention }

    /// A line for the status strip when the structure is not fully in order: the audit could not ask the model, or
    /// the consistency check left items open. Nil when everything follows the convention.
    var conventionNotice: String? {
        if let audit = state.audit, audit.status == .failed {
            return "结构审计未完成：\(audit.message ?? "模型没有回应")。下次整理会重试。"
        }
        if let report = state.consistency, !report.isClean {
            let retry = (state.audit?.attempts ?? 0) < ArchiveAuditState.maxAttempts ? "下次整理优先处理" : "多次整理仍未解决，请手动检查"
            return "一致性自检：\(report.summary)。\(retry)。"
        }
        return nil
    }

    /// Saves a new preference; the next run audits the whole structure under the changed convention.
    func savePreference(_ text: String) async throws {
        guard canInspectWorkspace, let service else { throw ArchiveError("请等待当前操作完成再修改整理偏好。") }
        changingWorkspace = true
        defer { changingWorkspace = false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        try await service.setPreference(trimmed == ArchiveConvention.defaultPreference ? nil : trimmed)
        state = await service.snapshot()
    }

    func setPreference(_ text: String) async {
        guard canInspectWorkspace, service != nil else { return }
        do {
            try await savePreference(text)
            organize()
        } catch { activity = .failed(error.localizedDescription) }
    }

    func openModelSettings() {
        NotificationCenter.default.post(name: .inchspaceOpenSettings, object: nil, userInfo: ["tab": SettingsTab.ai.rawValue])
    }

    func revealSelection(_ paths: Set<String>) {
        let urls = visibleItems.filter { paths.contains($0.path) }.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        selectedPaths.subtract(paths)
        AccessibilityNotification.Announcement("已在访达中显示 \(urls.count) 项").post()
    }

    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}


enum ArchiveBatchAction { case undo, retry, skip
    var title: String {
        switch self { case .undo: "撤销文件整理"; case .retry: "重试失败文件"; case .skip: "标记跳过" }
    }
    var consequence: String {
        switch self {
        case .undo: "会将有撤销记录的文件恢复到原名称和位置，其他项目会跳过。"
        case .retry: "仅重新整理选中的失败文件。模型可能移动或重命名这些文件。"
        case .skip: "文件保留在原处；内容未变化时，后续整理会跳过该文件。"
        }
    }
}

struct ArchiveBatchRequest: Identifiable {
    let id = UUID()
    let action: ArchiveBatchAction
    let rows: [ArchiveBrowserItem]
}
