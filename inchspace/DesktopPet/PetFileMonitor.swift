import AppKit
import Darwin

/// Track the identity of a file, not just its path. A download can replace an older file by rename.
nonisolated struct PetFile: Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let created: Int
        let nanos: Int
    }
    let id: ID
    let url: URL
    let bytes: Int64
    let modified: Int
    let nanos: Int
    let changed: Int
    let changeNanos: Int

    init?(_ url: URL) {
        let name = url.lastPathComponent.lowercased()
        guard !name.hasPrefix("."), !name.hasPrefix("~$"), !name.hasSuffix("~"),
              !Self.partials.contains(url.pathExtension.lowercased()), !name.hasSuffix(".icloud") else { return nil }
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in path.map { lstat($0, &info) } }) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0 else { return nil }
        self.url = url
        id = ID(device: info.st_dev, inode: info.st_ino, created: info.st_birthtimespec.tv_sec,
                nanos: info.st_birthtimespec.tv_nsec)
        bytes = info.st_size
        modified = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changeNanos = info.st_ctimespec.tv_nsec
    }

    static let partials: Set<String> = ["part", "partial", "crdownload", "download", "filepart", "tmp", "temp",
                                        "aria2", "td", "bc!", "!qb", "opdownload", "downloading", "clouddocs"]
    var current: Bool { Self(url) == self }

    var screenshot: Bool {
        let ext = url.pathExtension.lowercased()
        guard ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "pdf", "gif", "bmp"].contains(ext) else { return false }
        let marked = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return getxattr(path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, XATTR_NOFOLLOW) > 0
        }
        if marked { return true }
        // Some sync providers discard the system screenshot attribute.
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        return ["screenshot", "screen shot", "截屏", "截图", "螢幕截圖", "螢幕快照", "屏幕快照", "スクリーンショット"]
            .contains(where: name.hasPrefix) && name.contains(where: \.isNumber)
    }

    static func contents(of directory: URL) throws -> [PetFile] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [],
                                                               options: [.skipsHiddenFiles])
        return urls.compactMap(PetFile.init)
    }

    var waitingForDownload: Bool {
        bytes == 0 || FileManager.default.fileExists(atPath: url.path + ".aria2") ||
            FileManager.default.fileExists(atPath: url.path + ".part")
    }

    func accepts(_ kind: PetAlertKind, separateScreenshots: Bool) -> Bool {
        guard current, !waitingForDownload else { return false }
        if kind == .screenshots { return screenshot }
        return !separateScreenshots || !screenshot
    }
}

nonisolated struct PetFileChanges {
    private var known: Set<PetFile.ID>?
    var isReady: Bool { known != nil }
    private var sinceSnapshot = 0
    var needsSnapshot: Bool { !isReady || sinceSnapshot >= 1024 }

    mutating func forget(_ id: PetFile.ID) { known?.remove(id) }

    mutating func update(_ files: [PetFile], snapshot: Bool = true) -> [PetFile] {
        let fresh = files.filter { $0.bytes > 0 && known?.insert($0.id).inserted == true }
        if snapshot {
            known = Set(files.lazy.filter { $0.bytes > 0 }.map(\.id))
            sinceSnapshot = 0
        } else { sinceSnapshot += fresh.count }
        return fresh.sorted { ($0.modified, $0.nanos) < ($1.modified, $1.nanos) }
    }
}

extension PetAlertSink {
    private func folderKey(_ kind: PetAlertKind) -> String { "desktopPet.folder.\(kind.rawValue)" }

    func hasFolder(_ kind: PetAlertKind) -> Bool { defaults.data(forKey: folderKey(kind)) != nil }

    func folder(_ kind: PetAlertKind) throws -> URL {
        if let bookmark = defaults.data(forKey: folderKey(kind)) {
            return try SecurityScopedBookmarkService.resolveLocation(bookmark)
        }
        if kind == .downloads { return .downloadsDirectory }
        if kind == .desktopClutter { return .desktopDirectory }
        if let path = UserDefaults.standard.persistentDomain(forName: "com.apple.screencapture")?["location"] as? String,
           !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded, isDirectory: true) }
        }
        return .desktopDirectory
    }

    func setFolder(_ url: URL?, for kind: PetAlertKind) throws {
        guard kind == .screenshots || kind == .downloads else { return }
        let data = try url.map(SecurityScopedBookmarkService.makeLocationBookmark)
        defaults.set(data, forKey: folderKey(kind))
        restartFolder(kind)
    }

    func restartFolder(_ folder: PetAlertKind) {
        for item in enabled where item.petFolder == folder { restart(item) }
    }
}

extension PetAlertKind {
    var petFolder: PetAlertKind? {
        switch self {
        case .downloads, .duplicates, .largeDownloads, .downloadBacklog: .downloads
        case .screenshots, .screenshotClutter: .screenshots
        case .desktopClutter: .desktopClutter
        default: nil
        }
    }
}

/// An incomplete target is not history. A sidecar removal also counts as a change
/// to its target, so an interrupted download never needs a permanent polling task.
nonisolated struct PetFolderScan: Sendable {
    let files: [PetFile]
    let screenshots: Set<String>

    static func read(_ folder: URL, names: Set<String>? = nil, screenshots: Bool) throws -> Self {
        let urls = try names?.map { folder.appendingPathComponent($0, isDirectory: false) } ??
            FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])
        var incomplete: Set<String> = []
        if names == nil {
            for url in urls where ["aria2", "part"].contains(url.pathExtension.lowercased()) {
                incomplete.insert(url.deletingPathExtension().lastPathComponent)
            }
        }
        var files: [PetFile] = []
        var captures: Set<String> = []
        for url in urls {
            guard let file = PetFile(url), file.bytes > 0,
                  names == nil ? !incomplete.contains(file.url.lastPathComponent) : !file.waitingForDownload else { continue }
            files.append(file)
            if screenshots && file.screenshot { captures.insert(url.lastPathComponent) }
        }
        return Self(files: files, screenshots: captures)
    }

    /// Build a fresh plan only after the user asks to see it. Avoid sorting thousands of
    /// entries on the main thread or retaining snapshots in the pending alert queue.
    static func recent(_ folder: URL, screenshotsOnly: Bool) throws -> [PetFile] {
        let scan = try read(folder, screenshots: screenshotsOnly)
        let eligible = screenshotsOnly ? scan.files.filter { scan.screenshots.contains($0.url.lastPathComponent) } : scan.files
        let ordered = eligible.sorted { ($0.modified, $0.nanos) > ($1.modified, $1.nanos) }
        return Array(ordered.prefix(PetFileBatch.maxItems))
    }
}

typealias PetFolderInsightMonitor = PetFileMonitor

/// Subscribers to download or screenshot alerts share the same snapshot and FSEvents stream.
@MainActor
final class PetFileMonitor: PetAlertMonitor {
    private static let sources = NSMapTable<PetAlertSink, PetFolderSources>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    private let sources: PetFolderSources
    private let kind: PetAlertKind
    private let settle: Duration
    private var stream: PetFolderStream?
    var isReady: Bool { stream?.isReady == true }

    init(kind: PetAlertKind, sink: PetAlertSink, settle: Duration = .seconds(1.4)) {
        self.kind = kind
        self.settle = settle
        sources = Self.sources.object(forKey: sink) ?? PetFolderSources(sink: sink)
        Self.sources.setObject(sources, forKey: sink)
    }

    func start() {
        guard stream == nil, let folderKind = kind.petFolder else { return }
        let directory = try? sources.sink.folder(folderKind)
        if let old = sources.streams[folderKind], old.folder != directory || old.didFail {
            old.restart()
        }
        let stream = sources.streams[folderKind] ?? PetFolderStream(kind: folderKind, sink: sources.sink, settle: settle)
        sources.streams[folderKind] = stream
        self.stream = stream
        stream.add(kind)
    }

    func stop() {
        guard let stream, let folderKind = kind.petFolder else { return }
        self.stream = nil
        if stream.remove(kind) { sources.streams[folderKind] = nil }
    }

    isolated deinit { stop() }
}

@MainActor
private final class PetFolderSources {
    unowned let sink: PetAlertSink
    var streams: [PetAlertKind: PetFolderStream] = [:]
    init(sink: PetAlertSink) { self.sink = sink }
}

/// The initial snapshot never alerts. FSEvents triggers further scans, and only new candidates are
/// checked for stability. A continuous download cannot postpone other files in the same directory.
@MainActor
private final class PetFolderStream {
    private let kind: PetAlertKind
    private unowned let sink: PetAlertSink
    private let settle: Duration
    private lazy var watcher = ArchiveFolderWatcher(changedPaths: { [weak self] paths in self?.changed(paths) })
    private(set) var folder: URL?
    private(set) var didFail = false
    private var interests: Set<PetAlertKind> = []
    private var inventory: [String: PetFile] = [:]
    private var captures: Set<String> = []
    private var warnedAt: Int?
    private var countKind: PetAlertKind {
        switch kind {
        case .screenshots: .screenshotClutter
        case .desktopClutter: .desktopClutter
        default: .downloadBacklog
        }
    }
    private var resolvedPath = ""
    private var changedNames: Set<String> = []
    private var needsFullScan = true
    private var changes = PetFileChanges()
    var isReady: Bool { changes.isReady }
    private var scheduled: Task<Void, Never>?
    private var scanning: Task<Void, Never>?
    private var rescan = false
    private var followSystem: Task<Void, Never>?
    private var pending: [PetFile.ID: (URL, Task<Void, Never>)] = [:]
    private var progressToken: Any?
    private var inProgress: [UUID: Progress] = [:]

    init(kind: PetAlertKind, sink: PetAlertSink, settle: Duration = .seconds(1.4)) {
        self.kind = kind
        self.sink = sink
        self.settle = settle
    }

    func add(_ source: PetAlertKind) {
        interests.insert(source)
        if folder == nil { start() }
        else if source == countKind { checkCount() }
    }

    func remove(_ source: PetAlertKind) -> Bool {
        interests.remove(source)
        if source == countKind { warnedAt = nil }
        if interests.isEmpty { stop(); return true }
        return false
    }

    func restart() { stop(); start() }

    private func start() {
        guard folder == nil else { return }
        do {
            let directory = try sink.folder(kind)
            folder = directory
            resolvedPath = directory.resolvingSymlinksInPath().path
            guard watcher.start(url: directory, latency: 0.35) else { throw CocoaError(.fileReadNoPermission) }
            if kind == .downloads {
                // Foundation delivers both callbacks on the main thread. Some browsers publish
                // a progress object even when writing directly to the final filename.
                progressToken = Progress.addSubscriber(forFileURL: directory) { [weak self] progress in
                    guard progress.fileURL != nil else { return nil }
                    let id = UUID()
                    MainActor.assumeIsolated { self?.inProgress[id] = progress }
                    return { [weak self] in MainActor.assumeIsolated {
                        if let progress = self?.inProgress.removeValue(forKey: id), !progress.isCancelled,
                           let url = progress.fileURL { self?.changed([url.path]) }
                    } }
                }
            }
            scan()
            if kind == .screenshots, !sink.hasFolder(kind) {
                followSystem = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(30)) } catch { return }
                        guard let self else { return }
                        if (try? self.sink.folder(.screenshots)) != directory { self.sink.restartFolder(.screenshots); return }
                    }
                }
            }
        } catch { reportError() }
    }

    private func stop() {
        folder = nil
        watcher.stop()
        scheduled?.cancel()
        scheduled = nil
        if let progressToken { Progress.removeSubscriber(progressToken) }
        progressToken = nil
        inProgress.removeAll()
        scanning?.cancel()
        scanning = nil
        followSystem?.cancel()
        followSystem = nil
        for (_, task) in pending.values { task.cancel() }
        pending.removeAll()
        changes = PetFileChanges()
        changedNames.removeAll()
        needsFullScan = true
        rescan = false
        didFail = false
        inventory.removeAll()
        captures.removeAll()
        warnedAt = nil
    }

    isolated deinit { stop() }

    private func reportError() {
        didFail = true
        for source in interests { sink.status(source, "无法读取此文件夹，请重新选择，或在「隐私与安全性 → 文件与文件夹」中允许访问。") }
    }

    /// FSEvents also reports nested writes. Resolve only direct children against the authorized URL.
    private func changed(_ paths: [String]) {
        guard let folder else { return }
        if paths.isEmpty { needsFullScan = true }
        for path in paths {
            if path == resolvedPath || path == folder.path || changedNames.count >= 256 {
                needsFullScan = true
                break
            }
            let file = path as NSString
            guard file.deletingLastPathComponent == resolvedPath || file.deletingLastPathComponent == folder.path else { continue }
            let name = file.lastPathComponent
            guard !name.isEmpty, name != ".", name != ".." else { continue }
            changedNames.insert(name)
            if ["aria2", "part"].contains(file.pathExtension.lowercased()) {
                let target = (name as NSString).deletingPathExtension
                if !target.isEmpty, !target.hasPrefix(".") { changedNames.insert(target) }
            }
        }
        if needsFullScan || !changedNames.isEmpty { scheduleScan() }
    }

    private func scheduleScan() {
        guard scheduled == nil else { return }
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            scheduled = nil
            scan()
        }
    }

    private func scan() {
        guard let folder else { return }
        guard scanning == nil else { rescan = true; return }
        let full = needsFullScan || changes.needsSnapshot
        let names = changedNames
        changedNames = []
        needsFullScan = false
        scanning = Task { [weak self, kind] in
            let result = await Task.detached(priority: .utility) {
                Result { try PetFolderScan.read(folder, names: full ? nil : names, screenshots: kind == .screenshots) }
            }.value
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .success(let scan):
                didFail = false
                for source in interests { sink.status(source, nil) }
                let unfinished = Set(inProgress.values.filter { !$0.isFinished }.compactMap { $0.fileURL?.lastPathComponent })
                let files = scan.files.filter { !unfinished.contains($0.url.lastPathComponent) }
                if full { inventory.removeAll(keepingCapacity: true); captures.removeAll(keepingCapacity: true) }
                else { for name in names { inventory[name] = nil; captures.remove(name) } }
                for file in files { inventory[file.url.lastPathComponent] = file }
                captures.formUnion(scan.screenshots)
                checkCount()
                let arriving = changes.update(files, snapshot: full)
                if !sink.quiet, interests.contains(where: { $0 != self.countKind }) {
                    for file in files {
                        if let (url, _) = pending[file.id], url != file.url { check(file) }
                    }
                    let candidates = kind == .screenshots ? arriving.filter { self.captures.contains($0.url.lastPathComponent) } : arriving
                    // Match the organizer's limit. Most thumbnails in a burst would be
                    // immediately discarded when the waiting entries become a summary.
                    let batch = candidates.suffix(PetFileBatch.maxItems)
                    for file in batch { check(file, thumbnail: batch.count <= 4) }
                }
            case .failure:
                needsFullScan = true
                reportError()
            }
            scanning = nil
            if rescan { rescan = false; scan() }
        }
    }

    private func checkCount() {
        let source = countKind
        guard interests.contains(source), let folder else { return }
        let threshold = sink.limit(source)
        let count = source == .screenshotClutter ? captures.count : inventory.count
        guard count >= threshold else { warnedAt = nil; return }
        guard !sink.quiet, count >= (warnedAt.map { $0 + threshold } ?? threshold) else { return }
        warnedAt = count
        sink.post(PetFileBatch.clutter(source, count: count, folder: folder) { [weak self] in
            guard let self else { return false }
            return self.folder == folder && warnedAt != nil && interests.contains(source)
        })
    }

    private func check(_ candidate: PetFile, thumbnail: Bool = true) {
        pending[candidate.id]?.1.cancel()
        let task = Task { [weak self, kind, settle] in
            var file = candidate
            var delay = settle
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if sink.quiet { break }
                let separate = kind == .downloads && sink.isEnabled(.screenshots) &&
                    (try? sink.folder(.screenshots).resolvingSymlinksInPath().path) == self.folder?.resolvingSymlinksInPath().path
                let previous = file
                let (next, waiting) = await Task.detached(priority: .utility) {
                    let next = PetFile(previous.url)
                    return (next, next?.waitingForDownload == true)
                }.value
                guard !Task.isCancelled else { return }
                guard let next, next.id == candidate.id else {
                    // A writer may rename the file before the coalesced directory event arrives.
                    // Make the new name eligible even though the inode is already known.
                    changes.forget(candidate.id)
                    needsFullScan = true
                    scheduleScan()
                    break
                }
                if waiting || inProgress.values.contains(where: {
                    !$0.isFinished && $0.fileURL?.lastPathComponent == next.url.lastPathComponent
                }) {
                    changes.forget(candidate.id)
                    // Reconcile a marker removal that raced with the background stat call.
                    changed([next.url.path])
                    break
                }
                if next != file {
                    delay = min(.seconds(8), delay * 2)
                    file = next
                    continue
                }
                let otherFiles = interests.contains(.duplicates) ? inventory : [:]
                let shouldNotify = interests.contains(kind) ||
                    interests.contains(.largeDownloads) && next.bytes >= Int64(sink.limit(.largeDownloads)) * 1_000_000
                let result = await Task.detached(priority: .utility) { () -> (Bool, CGImage?, PetFile?) in
                    let original = next.original(in: otherFiles)
                    guard shouldNotify || original != nil else { return (false, nil, nil) }
                    guard next.accepts(kind, separateScreenshots: separate) else { return (false, nil, nil) }
                    return (true, thumbnail ? next.thumbnail() : nil, original)
                }.value
                guard !Task.isCancelled else { return }
                if !next.current { delay = settle; continue }
                if result.0 {
                    if let original = result.2, interests.contains(.duplicates), original.current {
                        sink.post(next.duplicateAlert(original: original, sink: sink, thumbnail: result.1))
                    } else if interests.contains(.largeDownloads), next.bytes >= Int64(sink.limit(.largeDownloads)) * 1_000_000 {
                        sink.post(next.largeAlert(sink: sink, thumbnail: result.1))
                    } else if interests.contains(kind) {
                        sink.post(next.alert(kind: kind, sink: sink, thumbnail: result.1))
                    }
                }
                break
            }
            if !Task.isCancelled { self?.pending[candidate.id] = nil }
        }
        pending[candidate.id] = (candidate.url, task)
    }
}
