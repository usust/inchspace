import Foundation

/// Each pipe has its own buffer, used only by its dispatch source's serial callbacks.
nonisolated final class RunnerLogBuffer {
    private var pending = Data()
    private var delivery: Task<Void, Never>?
    private static let limit = 16 * 1024

    func append(_ chunk: Data) -> String? {
        pending.append(chunk)
        let end: Data.Index
        if let newline = pending.lastIndex(where: { $0 == 10 || $0 == 13 }) {
            end = pending.index(after: newline)
        } else if pending.count >= Self.limit {
            end = completeUTF8End
        } else {
            return nil
        }
        let result = String(decoding: pending[..<end], as: UTF8.self)
        pending.removeSubrange(..<end)
        return result
    }

    // A partial UTF-8 scalar can leave at most three bytes before the next read.
    private var completeUTF8End: Data.Index {
        guard let lead = pending.suffix(3).lastIndex(where: { $0 & 0xc0 != 0x80 }) else { return pending.endIndex }
        let width: Int = switch pending[lead] {
        case 0xc2...0xdf: 2
        case 0xe0...0xef: 3
        case 0xf0...0xf4: 4
        default: 1
        }
        return pending.endIndex - lead < width ? lead : pending.endIndex
    }

    /// Cancel the dispatch source to end a read even when a descendant still owns the write end.
    static func read(from pipe: Pipe, consume: @escaping @MainActor @Sendable (String) async -> Void) async {
        let handle = pipe.fileHandleForReading
        let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: DispatchQueue(label: "vip.lylab.inchspace.runner-output", qos: .utility))
        let buffer = RunnerLogBuffer()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                source.setEventHandler {
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        source.cancel()
                        return
                    }
                    if let text = buffer.append(chunk) {
                        // Allow only one batch per pipe to wait for the UI.
                        source.suspend()
                        buffer.delivery = Task { @MainActor in
                            defer { source.resume() }
                            await consume(text)
                        }
                    }
                }
                source.setCancelHandler {
                    try? handle.close()
                    let tail = String(decoding: buffer.pending, as: UTF8.self)
                    // Cancellation can arrive while delivery is still suspended.
                    let delivery = buffer.delivery
                    Task { @MainActor in
                        await delivery?.value
                        if !tail.isEmpty { await consume(tail) }
                        continuation.resume()
                    }
                }
                source.activate()
            }
        } onCancel: {
            source.cancel()
        }
    }
}
