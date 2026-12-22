import Darwin
import Foundation

nonisolated struct ProcessResult: Sendable {
    let status: Int32
    let output: String
}

nonisolated final class CancellableProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var group: OwnedProcessGroup?
    private var cancelled = false
    @MainActor var onPublishing: (() throws -> Void)?
    @MainActor var publishWarning: String?

    func checkCancellation() throws {
        try Task.checkCancellation()
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }

    // Coordinate with the queue on the main actor before a rename can change the destination.
    @MainActor func beginPublishing() throws {
        try checkCancellation()
        try onPublishing?()
    }

    func launch(_ process: Process) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try process.run()
            self.process = process
            group = OwnedProcessGroup(process)
        }
    }

    fileprivate func finished(_ process: Process) {
        lock.withLock {
            guard self.process === process else { return }
            self.process = nil
            group = nil
        }
    }

    func cancel() {
        lock.withLock {
            guard !cancelled else { return }
            cancelled = true
            stopProcess()
        }
    }

    /// A failed command must not cancel a transfer's subsequent cleanup commands.
    fileprivate func stopAfterFailure() {
        lock.withLock { if !cancelled { stopProcess() } }
    }

    private func stopProcess() {
        guard let process else { return }
        if group?.send(SIGTERM) != true, process.isRunning { process.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [group] in
            if group?.send(SIGKILL) != true, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }
}

enum OpenSSHProcess {
    /// Values passed through `-o` are parsed again using ssh_config syntax.
    /// Quote them here so paths containing spaces remain a single value.
    static func configurationOption(_ keyword: String, value: String) -> String {
        let escapedValue = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\(keyword)=\"\(escapedValue)\""
    }

    nonisolated static func run(
        executable: String,
        arguments: [String],
        input: Data? = nil,
        environment: [String: String]? = nil,
        cancellation: CancellableProcess? = nil,
        timeout: Duration? = nil,
        outputLimit: Int = 64 * 1024 * 1024
    ) async throws -> ProcessResult {
        let token = cancellation ?? CancellableProcess()
        return try await withTaskCancellationHandler {
            try token.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                // Blocking pipe I/O must not occupy Swift's cooperative executor.
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try execute(executable, arguments: arguments, input: input, environment: environment,
                                    token: token, timeout: timeout, outputLimit: outputLimit)
                    })
                }
            }
        } onCancel: { token.cancel() }
    }

    nonisolated private static func execute(_ executable: String, arguments: [String], input: Data?, environment: [String: String]?,
                                            token: CancellableProcess, timeout: Duration?, outputLimit: Int) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let stdin = input.map { _ in Pipe() }
        if let stdin { process.standardInput = stdin }
        try token.launch(process)
        defer { token.finished(process) }
        do {
            let data = try communicate(process, token: token, input: input ?? Data(),
                                       writer: stdin?.fileHandleForWriting, reader: output.fileHandleForReading,
                                       deadline: timeout.map { .now + $0 }, outputLimit: outputLimit)
            try token.checkCancellation()
            return ProcessResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        } catch {
            token.stopAfterFailure()
            process.waitUntilExit()
            try token.checkCancellation()
            throw error
        }
    }

    /// A child may fill stdout before it reads the rest of stdin. Service both
    /// pipes together, and don't wait forever for EOF from an inherited writer.
    nonisolated private static func communicate(_ process: Process, token: CancellableProcess, input: Data,
        writer: FileHandle?, reader: FileHandle, deadline: ContinuousClock.Instant?, outputLimit: Int) throws -> Data {
        var pipes = [pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0),
                     pollfd(fd: writer?.fileDescriptor ?? -1, events: Int16(POLLOUT), revents: 0)]
        if let writer {
            let fd = writer.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        }
        var sent = 0
        var drainDeadline: ContinuousClock.Instant?
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            try token.checkCancellation()
            if let deadline, .now >= deadline { throw RemoteFileError.timeout }
            if pipes[1].fd >= 0, sent == input.count {
                try writer?.close()
                pipes[1].fd = -1
            }
            let running = process.isRunning
            if !running {
                if sent < input.count, process.terminationStatus == 0 { throw POSIXError(.EPIPE) }
                pipes[1].fd = -1
                if let drainDeadline, .now >= drainDeadline { return output }
                if drainDeadline == nil { drainDeadline = .now + .milliseconds(100) }
            }
            let delay: Int32 = running ? (pipes[0].fd == -1 ? 5 : 100) : 0
            let ready = poll(&pipes, 2, delay)
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { throw POSIXError(.EIO) }
            if pipes[0].revents != 0 {
                let count = read(pipes[0].fd, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw POSIXError(.EIO) }
                if count == 0 { pipes[0].fd = -1 }
                guard output.count + count <= outputLimit else {
                    throw RemoteFileError.processFailed("命令输出过大，已停止读取。请缩小操作范围后重试。")
                }
                output.append(contentsOf: chunk.prefix(count))
            } else if !running {
                return output
            }
            if pipes[1].revents != 0 {
                let count = input.withUnsafeBytes { bytes in
                    write(pipes[1].fd, bytes.baseAddress?.advanced(by: sent), min(32 * 1024, input.count - sent))
                }
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else { throw POSIXError(.EPIPE) }
                sent += count
            }
        }
    }
}
