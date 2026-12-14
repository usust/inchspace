import Darwin
import Foundation

/// Only counts cross the boundary from pages that own private chats or diagnostic reports.
@MainActor
final class AIChatPageCounts {
    var codex: (total: Int, archived: Int)?
    var inspections: (checked: Int, warnings: Int, failed: Int)?
}

/// Anchor a local directory or app bundle to the object the user reviewed.
private nonisolated struct AIChatDirectoryIdentity: Sendable, Equatable, Encodable {
    let device: dev_t
    let inode: ino_t
    let changed: Int
    let nanoseconds: Int

    private static func localPath(_ path: String) -> String {
        path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    init(_ url: URL) throws {
        let path = url.path
        let local = Self.localPath(path)
        var info = stat()
        guard url.isFileURL, (url.host ?? "").isEmpty, !path.utf8.contains(0), !url.pathComponents.contains(".."),
              fstatat(AT_FDCWD, local, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, info.st_mode & S_IFMT == S_IFDIR,
              try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw AIChatToolError.staleTarget }
        device = info.st_dev
        inode = info.st_ino
        changed = info.st_ctimespec.tv_sec
        nanoseconds = info.st_ctimespec.tv_nsec
    }

    @concurrent static func favorite(at url: URL, bookmark: Data?, bundleID: String?) async throws -> Self {
        try Task.checkCancellation()
        let selected: URL
        if let bookmark {
            var stale = false
            selected = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale, localPath(selected.path) == localPath(url.path) else { throw AIChatToolError.staleTarget }
        } else { selected = url }
        let scoped = selected.startAccessingSecurityScopedResource()
        defer { if scoped { selected.stopAccessingSecurityScopedResource() } }
        let identity = try Self(selected)
        if let bundleID {
            guard !bundleID.isEmpty, selected.pathExtension.lowercased() == "app",
                  let info = Bundle(url: selected)?.infoDictionary, info["CFBundlePackageType"] as? String == "APPL",
                  info["CFBundleIdentifier"] as? String == bundleID else { throw AIChatToolError.unavailable }
        } else {
            guard try selected.resourceValues(forKeys: [.isPackageKey]).isPackage == false else { throw AIChatToolError.unavailable }
        }
        try Task.checkCancellation()
        return identity
    }
}

nonisolated struct AIChatAppSelection: Sendable, Equatable {
    let url: URL
    private let identity: AIChatDirectoryIdentity

    init(url: URL) throws {
        guard url.pathExtension.lowercased() == "app" else { throw AIChatToolError.staleTarget }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        self.url = url
        identity = try AIChatDirectoryIdentity(url)
    }

    @concurrent func languages(service: AppLanguageService) async throws -> AIChatToolOutput {
        try Task.checkCancellation()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try? AIChatDirectoryIdentity(url)) == identity else { throw AIChatToolError.staleTarget }
        guard let app = try? service.inspect(url) else { throw AIChatToolError.unavailable }
        try Task.checkCancellation()
        guard (try? AIChatDirectoryIdentity(url)) == identity else { throw AIChatToolError.staleTarget }
        // A bundle can declare arbitrary strings as localizations. Only emit known language names.
        let locale = Locale(identifier: "zh-Hans")
        let known = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))
        var languages = Set<String>()
        for code in app.languages where code.utf8.count < 64 {
            let language = Locale.Language(identifier: code)
            guard let base = language.languageCode?.identifier, known.contains(base) else { continue }
            if base == "zh" {
                switch language.script?.identifier {
                case "Hans": languages.insert("简体中文")
                case "Hant": languages.insert("繁体中文")
                default: languages.insert("中文")
                }
            } else if let name = locale.localizedString(forLanguageCode: base), name.utf8.count <= 48 {
                languages.insert(name)
            }
        }
        guard !languages.isEmpty else { return .init("未识别到所选应用声明的本地化语言。") }
        let examples = languages.sorted().prefix(16).joined(separator: "、")
        return .init("所选应用声明的语言中识别到 \(languages.count) 种，包含\(examples)\(languages.count > 16 ? "等" : "")。")
    }
}

@MainActor
struct AIChatWorkspaceTools {
    private let library: @MainActor () throws -> LaunchpadLibrary
    private let counts: AIChatPageCounts
    private let open: @MainActor (LaunchItem) async throws -> Void

    init(library: @escaping @MainActor () throws -> LaunchpadLibrary, counts: AIChatPageCounts,
         open: @escaping @MainActor (LaunchItem) async throws -> Void = { _ = try await LaunchpadOpenService.open($0) }) {
        self.library = library
        self.counts = counts
        self.open = open
    }

    private struct Selection: Encodable {
        let item: LaunchItem
        let identity: AIChatDirectoryIdentity?
    }

    private func currentLibrary() throws -> LaunchpadLibrary {
        guard let value = try? library(), Set(value.items.map(\.id)).count == value.items.count else {
            throw AIChatToolError.unavailable
        }
        return value
    }

    func favorites() async throws -> [AIChatToolTarget] {
        var targets = [AIChatToolTarget]()
        let items = try currentLibrary().items
        for item in items {
            try Task.checkCancellation()
            if let (target, _) = try? await resolve(item) { targets.append(target) }
        }
        try Task.checkCancellation()
        guard try currentLibrary().items == items else { throw AIChatToolError.staleTarget }
        return targets
    }

    /// Use only saved absolute local paths and ordinary web links. Do not resolve fallback apps by bundle ID,
    /// mount a volume, or navigate to a changed bookmark when preparing an approval.
    private func resolve(_ item: LaunchItem) async throws -> (AIChatToolTarget, LaunchItem) {
        guard item.isAvailable else { throw AIChatToolError.unavailable }
        var pinned = item
        let destination: String
        let identity: AIChatDirectoryIdentity?
        switch (item.category, item.target) {
        case (.website, .website(let raw)):
            guard let url = LaunchpadOpenService.normalizedWebsiteURL(from: raw),
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw AIChatToolError.unavailable
            }
            identity = nil
            destination = url.absoluteString
            pinned.target = .website(url: destination)
        case (.directory, .directory(let path)), (.application, .application(_, .some(let path))):
            guard path.hasPrefix("/"), path != "/", !path.contains(where: { $0.isNewline || $0 == "\0" }) else {
                throw AIChatToolError.unavailable
            }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let bundleID: String?
            if case .application(let id, _) = item.target {
                bundleID = id
                pinned.target = .application(bundleIdentifier: "", path: path)
            } else { bundleID = nil }
            identity = try await AIChatDirectoryIdentity.favorite(at: url, bookmark: item.bookmarkData, bundleID: bundleID)
            destination = url.path
        default: throw AIChatToolError.unavailable
        }
        pinned.bookmarkData = nil // No bookmark or bundle lookup can substitute a different target during dispatch.
        let selection = Selection(item: item, identity: identity)
        let snapshot = try AIChatToolTarget.Snapshot(id: item.id, title: item.name,
                                                     detail: "\(item.category.title) · \(destination)", configuration: selection)
        return (.favorite(snapshot), pinned)
    }

    func execute(_ tool: AIChatTool, target: AIChatToolTarget?) async throws -> AIChatToolOutput {
        try Task.checkCancellation()
        guard target?.matches(tool) ?? (tool.resource == .none) else { throw AIChatToolError.staleTarget }
        switch tool {
        case .launchpadSummary:
            let value = try currentLibrary()
            let types = LaunchItemCategory.allCases.map { category in
                "\(category.title) \(value.items.filter { $0.category == category }.count) 项"
            }
            return .init("启动台共 \(value.items.count) 项收藏，\(types.joined(separator: "，"))，分组 \(value.groups.count) 个。")
        case .openFavorite:
            guard case .favorite(let approved) = target, let item = try currentLibrary().items.first(where: { $0.id == approved.id }),
                  let (current, pinned) = try? await resolve(item), current == target,
                  try currentLibrary().items.contains(item) else { throw AIChatToolError.staleTarget }
            try Task.checkCancellation()
            do { try await open(pinned) }
            catch is CancellationError { throw CancellationError() }
            catch { throw AIChatToolError.executionFailed }
            return .init("已请求打开所选的启动台\(item.category.title)。", submitted: true)
        case .codexSummary:
            guard let value = counts.codex else { return .init("尚无 Codex 对话统计，请先前往 Codex 对话载入列表。") }
            return .init("Codex 对话上次载入共 \(value.total) 个，已归档 \(value.archived) 个，未归档 \(value.total - value.archived) 个。")
        case .inspectionSummary:
            guard let value = counts.inspections else { return .init("尚无应用检测统计，请先在应用修复中手动检测。") }
            return .init("应用修复上次已检测 \(value.checked) 个应用，其中 \(value.warnings) 个有异常，另有 \(value.failed) 个检测失败。")
        default: throw AIChatToolError.invalidCall
        }
    }
}
