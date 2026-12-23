import CoreServices
import Foundation

/// Reports changes below a folder using FSEvents, coalesced by the system latency.
/// The folder's security scope is held for the watcher's lifetime so events keep flowing in the sandbox.
@MainActor
final class ArchiveFolderWatcher {
    private var stream: FSEventStreamRef?
    private var generation = UUID()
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

    isolated deinit { stop() }

    func start(url: URL, latency: TimeInterval = 3) -> Bool {
        stop()
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { source, info, _, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<ArchiveFolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let changedPaths = watcher.includesPaths ? (unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []) : []
            let identifier = UInt(bitPattern: source)
            // The stream is bound to the main queue below. A queued delivery can
            // outlive stop() and even a restart of the same watcher.
            MainActor.assumeIsolated {
                guard let stream = watcher.stream, UInt(bitPattern: stream) == identifier else { return }
                watcher.enqueue(changedPaths)
            }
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
        generation = UUID()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        releaseScope()
    }

    func enqueue(_ paths: [String]) {
        let ticket = generation
        Task { @MainActor [weak self] in
            guard let self, ticket == generation, isRunning else { return }
            handler(paths)
        }
    }

    private func releaseScope() {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }
}
