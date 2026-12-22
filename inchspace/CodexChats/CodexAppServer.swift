import Darwin
import Foundation

/// A short-lived local stdio connection. Requests are sequential and Codex may
/// interleave notifications with a response, including in the same pipe read.
nonisolated final class CodexAppServer {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffered = Data()
    private var requestID = 0

    init(executable: URL, environment: [String: String]) throws {
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.environment = environment
        // The history is user-wide. Avoid inheriting a project as the server's cwd.
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    func initialize() throws {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        let _: EmptyResponse = try request("initialize", params: [
            "clientInfo": ["name": "inchspace", "version": version]
        ])
        try send(["method": "initialized"])
    }

    struct EmptyResponse: Decodable {}

    private struct Reply<Result: Decodable>: Decodable {
        let id: Int?
        let method: String?
        let result: Result?
        let error: ServerError?
    }

    private struct ServerError: Decodable {
        // A server message can include conversation text or private local paths.
        let code: Int
    }

    func request<T: Decodable>(_ method: String, params: [String: Any]) throws -> T {
        try Task.checkCancellation()
        requestID += 1
        try send(["id": requestID, "method": method, "params": params])
        let deadline = ContinuousClock.now + .seconds(60)
        // A list page contains up to 100 previews, unlike the small initialize/delete replies.
        let lineLimit = (method == "thread/list" ? 16 : 4) * 1024 * 1024
        while true {
            let line = try readLine(until: deadline, limit: lineLimit)
            guard let reply = try? JSONDecoder().decode(Reply<T>.self, from: line) else {
                throw CodexChatError.message("无法识别 Codex 的响应格式，请更新 Codex 后刷新列表。")
            }
            guard reply.method == nil, reply.id == requestID else { continue }
            if let error = reply.error {
                if error.code == -32601 {
                    throw CodexChatError.message("当前 Codex 版本不支持此操作，请更新 Codex 后重试。")
                }
                throw CodexChatError.message("本机 Codex 未能完成操作（错误码 \(error.code)），请刷新列表核对对话状态。")
            }
            guard let result = reply.result else {
                throw CodexChatError.message("无法识别 Codex 返回的结果。")
            }
            return result
        }
    }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func readLine(until deadline: ContinuousClock.Instant, limit: Int) throws -> Data {
        var scanFrom = buffered.startIndex
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var chunk = [UInt8](repeating: 0, count: 32 * 1024)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let end = buffered[scanFrom...].firstIndex(of: 0x0A) {
                let line = buffered[..<end]
                buffered = Data(buffered[(end + 1)...])
                return line
            }
            guard buffered.count <= limit else {
                throw CodexChatError.message("本机 Codex 返回的单条响应过大，已停止读取。请在 Codex 中核对对话状态。")
            }
            scanFrom = buffered.endIndex
            let ready = poll(&descriptor, 1, 250)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // Allow exactly one extra byte for the newline, even if the pipe never closes.
            let count = Darwin.read(descriptor.fd, &chunk, min(chunk.count, limit + 1 - buffered.count))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                throw CodexChatError.message("本机 Codex 服务已退出。请检查 Codex 是否能正常启动，再刷新列表。")
            }
            buffered.append(contentsOf: chunk.prefix(count))
        }
        throw CodexChatError.message("等待 Codex 响应超时，请刷新列表以核对对话状态。")
    }
}
