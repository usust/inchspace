import Foundation

nonisolated struct FileSyncWatchEvent: Decodable, Sendable {
    let `protocol`: Int
    let type: String
    let message: String?

    static func parse(_ line: Data) throws -> FileSyncWatchEvent {
        let event: FileSyncWatchEvent
        do { event = try JSONDecoder().decode(Self.self, from: line) }
        catch { throw RemoteFileError.processFailed("监听程序返回异常：" + String(decoding: line.prefix(1000), as: UTF8.self)) }
        guard event.protocol == 1, ["ready", "change", "rescan", "heartbeat", "error"].contains(event.type) else {
            throw RemoteFileError.processFailed("监听程序版本不兼容，请下载并更新 Linux AMD64 监听程序。")
        }
        if event.type == "error" { throw RemoteFileError.processFailed(event.message ?? "远程监听失败。") }
        return event
    }
}

/// Dedicated process lifetime for an SSH stream. Closing stdin also stops the remote watcher.
nonisolated final class FileSyncWatchSession: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var input: Pipe?
    private var stopped = false

    func stop() {
        lock.withLock {
            stopped = true
            try? input?.fileHandleForWriting.close()
            input = nil
            if let process, process.isRunning { process.terminate() }
        }
    }

    func events(executable: String, arguments: [String]) -> AsyncThrowingStream<FileSyncWatchEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(128)) { continuation in
            let reader = Task.detached(priority: .utility) { [self] in
                let process = Process()
                let output = Pipe()
                let input = Pipe()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardOutput = output
                process.standardError = output
                process.standardInput = input
                do {
                    try lock.withLock {
                        guard !stopped else { throw CancellationError() }
                        self.process = process; self.input = input
                        try process.run()
                    }
                    var buffer = Data()
                    while !Task.isCancelled {
                        let data = output.fileHandleForReading.availableData
                        if data.isEmpty { break }
                        buffer.append(data)
                        while let newline = buffer.firstIndex(of: 10) {
                            let line = Data(buffer[..<newline])
                            buffer.removeSubrange(...newline)
                            if !line.isEmpty { continuation.yield(try FileSyncWatchEvent.parse(line)) }
                        }
                        guard buffer.count <= 16384 else { throw RemoteFileError.processFailed("监听程序返回的数据过长。") }
                    }
                    process.waitUntilExit()
                    if lock.withLock({ stopped }) || Task.isCancelled { throw CancellationError() }
                    let detail = String(decoding: buffer.prefix(1000), as: UTF8.self)
                    throw RemoteFileError.processFailed("远程监听已断开（\(process.terminationStatus)）。\(detail)")
                } catch {
                    stop()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable [self] _ in stop(); reader.cancel() }
        }
    }
}
