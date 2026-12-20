import CoreServices
import Foundation

/// Reports changes below a folder using FSEvents, coalesced by the system latency.
/// The folder's security scope is held for the watcher's lifetime so events keep flowing in the sandbox.
@MainActor
final class ArchiveFolderWatcher {
    private var stream: FSEventStreamRef?
    private var scopedURL: URL?
    private let handler: @MainActor ([String]) -> Void
    private nonisolated let includesPaths: Bool

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = { _ in handler() }
        self.includesPaths = false
    }

    init(changedPaths: @escaping @MainActor ([String]) -> Void) {
        self.handler = changedPaths
        self.includesPaths = true
    }

    var isRunning: Bool { stream != nil }

    func start(url: URL, latency: TimeInterval = 3) -> Bool {
        stop()
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<ArchiveFolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let changedPaths = watcher.includesPaths ? (unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []) : []
            Task { @MainActor in watcher.handler(changedPaths) }
        }
        var flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
        if includesPaths { flags |= kFSEventStreamCreateFlagUseCFTypes }
        guard let created = FSEventStreamCreate(nil, callback, &context, [url.path] as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                                FSEventStreamCreateFlags(flags)) else {
            releaseScope()
            return false
        }
        FSEventStreamSetDispatchQueue(created, DispatchQueue.main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            releaseScope()
            return false
        }
        stream = created
        return true
    }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        releaseScope()
    }

    private func releaseScope() {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }
}
