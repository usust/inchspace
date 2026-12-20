import Darwin
import Foundation

/// Read only changed, local rollout files. Message content and tool output are
/// never decoded, stored in the monitor or included in a notification.
actor PetCodexEvents {
    private let root: URL
    private let since: Date
    private struct Cursor {
        let inode: ino_t
        var position: UInt64
    }
    private var offsets: [UUID: Cursor] = [:]
    private var lastCompletion: [UUID: Date] = [:]

    init(root: URL, since: Date) {
        self.root = root.standardizedFileURL
        self.since = since
    }

    nonisolated static func sessionsDirectory(home: String?) -> URL {
        let directory = home.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
        return directory.appending(path: "sessions", directoryHint: .isDirectory).standardizedFileURL
    }

    private struct Metadata: Decodable {
        struct Payload: Decodable { let id: UUID; let source: String }
        let type: String
        let payload: Payload
    }

    private struct Event: Decodable {
        struct Payload: Decodable { let type: String }
        let type: String
        let timestamp: String
        let payload: Payload
    }

    private func threadID(_ file: URL) -> UUID? {
        let parts = file.standardizedFileURL.pathComponents
        let count = root.pathComponents.count
        guard parts.count == count + 4, parts.starts(with: root.pathComponents),
              zip(parts[count...], [4, 2, 2]).allSatisfy({ $0.count == $1 && $0.allSatisfy(\.isNumber) }),
              file.lastPathComponent.hasPrefix("rollout-"), file.pathExtension == "jsonl" else { return nil }
        return UUID(uuidString: String(file.deletingPathExtension().lastPathComponent.suffix(36)))
    }

    func completed(in file: URL) -> [UUID] {
        guard !Task.isCancelled, let id = threadID(file) else { return [] }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == getuid(), status.st_nlink == 1, status.st_size > 0 else { return [] }
        let size = UInt64(status.st_size)
        var start: UInt64 = 0
        if let cursor = offsets[id], cursor.inode == status.st_ino, cursor.position <= size {
            start = cursor.position
        } else {
            // Verify this is a top-level conversation, not an internal sub-agent rollout.
            guard let first = try? handle.read(upToCount: 256 * 1024), let end = first.firstIndex(of: 10),
                  let header = try? JSONDecoder().decode(Metadata.self, from: first[..<end]),
                  header.type == "session_meta", header.payload.id == id,
                  ["cli", "vscode", "appServer", "app_server", "exec", "desktop", "unknown"].contains(header.payload.source)
            else { return [] }
            start = UInt64(end + 1)
        }

        guard start < size else { return [] }
        // A bounded tail keeps a burst of output or a resumed old conversation cheap.
        let length = min(size - start, 1_048_576)
        let offset = size - length
        guard (try? handle.seek(toOffset: offset)) != nil,
              let bytes = try? handle.read(upToCount: Int(length)), let end = bytes.lastIndex(of: 10) else { return [] }
        if offsets.count >= 256 { offsets = [:] }
        offsets[id] = Cursor(inode: status.st_ino, position: offset + UInt64(end + 1))
        let marker = Data("task_complete".utf8)
        var results: [UUID] = []
        for line in bytes[..<end].split(separator: 10, omittingEmptySubsequences: true) {
            guard !Task.isCancelled else { return [] }
            guard line.range(of: marker) != nil,
                  let record = try? JSONDecoder().decode(Event.self, from: line),
                  record.type == "event_msg", record.payload.type == "task_complete",
                  let timestamp = (try? Date(record.timestamp, strategy: .iso8601.time(includingFractionalSeconds: true)))
                    ?? (try? Date(record.timestamp, strategy: .iso8601)),
                  timestamp > (lastCompletion[id] ?? since), timestamp <= Date().addingTimeInterval(5) else { continue }
            lastCompletion[id] = timestamp
            results.append(id)
        }
        return results
    }
}
