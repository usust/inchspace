import CoreServices
import Foundation

/// Coalesces Drive directory notifications so an iCloud sync burst causes one refresh.
@MainActor
final class MacCloudDirectoryWatcher {
    private var stream: FSEventStreamRef?
    private var scopedURL: URL?
    private var generation = UUID()
    private var pending: Task<Void, Never>?
    private let change: @MainActor () -> Void

    init(change: @escaping @MainActor () -> Void) {
        self.change = change
    }

    var isRunning: Bool { stream != nil }

    isolated deinit { stop() }

    func start(url: URL, latency: TimeInterval = 0.35) -> Bool {
        stop()
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<MacCloudDirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.enqueue() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(nil, callback, &context, [url.path] as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                                latency, flags) else {
            releaseScope()
            return false
        }
        FSEventStreamSetDispatchQueue(created, .main)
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
        pending?.cancel()
        pending = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        releaseScope()
    }

    private func enqueue() {
        guard stream != nil else { return }
        let ticket = generation
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, ticket == generation, stream != nil, !Task.isCancelled else { return }
            pending = nil
            change()
        }
    }

    private func releaseScope() {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }
}
