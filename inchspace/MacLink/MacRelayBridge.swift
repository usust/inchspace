import Darwin
import Foundation

/// The bundled WebRTC process receives only a per-device token via stdin. SSH,
/// the device's identity and all plaintext stay in the application process.
nonisolated final class MacRelayBridge: @unchecked Sendable {
    typealias Handler = @Sendable (Data, String) async -> Data?
    private struct Command: Encodable {
        let op: String
        var id: String?, host: String?, port: Int?, pin: String?, token: String?, forceRelay: Bool?
        var peers: [String]?, peer: String?, tag: String?, data: Data?
    }
    private struct Event: Decodable {
        let op: String
        var peer: String?, peers: [String]?, tag: String?, data: Data?, route: String?
    }
    private struct Pending {
        var peer: String
        var continuation: CheckedContinuation<Data, Error>
    }
    private struct Binding: Equatable {
        var id: String
        var endpoint: MacRelayEndpoint
        var forceRelay: Bool
    }
    private static let offline = MacLinkError("未能建立实时连接。请检查两台 Mac 的网络和私有中继。")
    private static let limit = MacCloudPacket.maxSize + 37
    private let executable: URL
    private let queue = DispatchQueue(label: "vip.lylab.inchspace.relay", qos: .userInitiated)
    private let writer = DispatchQueue(label: "vip.lylab.inchspace.relay.input", qos: .userInitiated)
    // The queue owns all mutable state. A generation isolates callbacks from terminated helpers.
    private var generation = UUID()
    private var process: Process?
    private var pipe: FileHandle?
    private var binding: Binding?
    private var allowed = Set<String>()
    private var state = MacRelayStatus()
    private var pending = [String: Pending]()
    private var handlers = [UUID: Task<Void, Never>]()
    private var receive: Handler?
    private var retryAfter = Date.distantPast

    init(executable: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/inchspace-bridge")) {
        self.executable = executable
    }

    var status: MacRelayStatus { queue.sync { state } }

    func configure(localID: String, endpoint: MacRelayEndpoint?, forceRelay: Bool, peers: Set<String>, receive: @escaping Handler) {
        queue.sync {
            guard let endpoint else { shutdown(); return }
            let next = Binding(id: localID, endpoint: endpoint, forceRelay: forceRelay)
            if next != binding { shutdown(); binding = next; retryAfter = .distantPast }
            self.receive = receive
            if process == nil {
                guard Date() >= retryAfter else { return }
                allowed = peers
                launch(next)
            } else if peers != allowed {
                allowed = peers
                state.routes = state.routes.filter { peers.contains($0.key) }
                for (tag, entry) in pending where !peers.contains(entry.peer) { finish(tag, .failure(Self.offline)) }
                send(Command(op: "allow", peers: peers.sorted()))
            }
        }
    }

    private func launch(_ config: Binding) {
        let proc = Process(), input = Pipe(), output = Pipe()
        let run = UUID()
        generation = run
        proc.executableURL = executable
        proc.environment = ["PATH": "/usr/bin:/bin"]
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try proc.run() } catch {
            state = MacRelayStatus(message: "无法启动中继组件，请检查寸空间安装包。")
            retryAfter = Date().addingTimeInterval(30)
            return
        }
        process = proc
        pipe = input.fileHandleForWriting
        state = MacRelayStatus()
        let destination = config.endpoint
        send(.init(op: "start", id: config.id, host: destination.host, port: destination.port, pin: destination.pin,
                   token: destination.token, forceRelay: config.forceRelay, peers: allowed.sorted()))
        let stream = output.fileHandleForReading
        // Parse incrementally. Do not repeatedly scan the accumulated prefix of a large file.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                try? stream.close()
                self?.ended(run)
            }
            // FileHandle.read(upToCount:) can wait for the full count on a pipe.
            // Handle short status events as soon as the helper flushes them.
            var buffer = Data(), bytes = Data(count: 128 * 1024)
            while true {
                let count = bytes.withUnsafeMutableBytes { Darwin.read(stream.fileDescriptor, $0.baseAddress!, $0.count) }
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { return }
                var cursor = bytes.startIndex
                while cursor < count {
                    let newline = bytes[cursor..<count].firstIndex(of: 10) ?? count
                    buffer.append(bytes[cursor..<newline])
                    guard buffer.count <= Self.limit * 4 / 3 + 4096 else { return }
                    if newline == count { break }
                    guard let event = try? JSONDecoder().decode(Event.self, from: buffer),
                          let self, self.queue.sync(execute: { self.accept(event, run: run) }) else { return }
                    buffer.removeAll(keepingCapacity: false)
                    cursor = newline + 1
                }
            }
        }
    }

    private func ended(_ run: UUID) {
        queue.async { [weak self] in
            guard let self, self.generation == run else { return }
            let previous = self.binding
            self.shutdown()
            self.binding = previous
            self.state.message = "中继连接中断，正在尝试重新连接。"
            self.retryAfter = Date().addingTimeInterval(5)
        }
    }

    private func accept(_ event: Event, run: UUID) -> Bool {
        guard generation == run else { return false }
        switch event.op {
        case "ready": state.online = true; state.message = nil
        case "offline":
            state = MacRelayStatus(message: "暂时无法连接中继，请检查服务器及网络。")
            failAll()
        case "peers": state.peers = Set(event.peers ?? []).intersection(allowed)
        case "route":
            guard let peer = event.peer, allowed.contains(peer) else { break }
            if let route = event.route, ["p2p", "relay"].contains(route) { state.routes[peer] = route }
            else { state.routes[peer] = nil }
        case "error":
            if let tag = event.tag { finish(tag, .failure(Self.offline)) }
            else if !state.online { state.message = "中继认证或连接失败，正在重试。" }
        case "data":
            guard let peer = event.peer, allowed.contains(peer), let bytes = event.data,
                  bytes.count > 37, bytes.count <= Self.limit,
                  let tag = String(data: bytes.dropFirst().prefix(36), encoding: .utf8), UUID(uuidString: tag)?.uuidString == tag else { break }
            let payload = Data(bytes.dropFirst(37))
            if bytes.first == 1 {
                if pending[tag]?.peer == peer { finish(tag, .success(payload)) }
            } else if bytes.first == 0, let receive, handlers.count < 5 {
                let key = UUID()
                handlers[key] = Task { [weak self] in
                    let result = await receive(payload, peer)
                    guard let self else { return }
                    self.queue.async {
                        guard self.generation == run else { return }
                        self.handlers[key] = nil
                        guard self.allowed.contains(peer), let result else { return }
                        self.sendFrame(result, peer: peer, tag: tag, reply: true)
                    }
                }
            }
        default: break
        }
        return true
    }

    private func sendFrame(_ bytes: Data, peer: String, tag: String, reply: Bool) {
        guard bytes.count <= MacCloudPacket.maxSize else { return }
        var data = Data([reply ? 1 : 0])
        data.append(contentsOf: tag.utf8)
        data.append(bytes)
        send(Command(op: "send", peer: peer, tag: tag, data: data))
    }

    private func send(_ command: Command) {
        guard let pipe else { return }
        let run = generation
        writer.async { [weak self] in
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .withoutEscapingSlashes
                var data = try encoder.encode(command)
                data.append(10)
                try pipe.write(contentsOf: data)
            } catch { self?.ended(run) }
        }
    }

    func exchange(_ bytes: Data, peer: String, timeout: TimeInterval = 18) async throws -> Data {
        try Task.checkCancellation()
        let tag = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.sync {
                    guard !Task.isCancelled, state.online, allowed.contains(peer), state.peers.contains(peer),
                          pending.count < 5, bytes.count <= MacCloudPacket.maxSize else {
                        return continuation.resume(throwing: Self.offline)
                    }
                    pending[tag] = Pending(peer: peer, continuation: continuation)
                    sendFrame(bytes, peer: peer, tag: tag, reply: false)
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(tag, .failure(Self.offline)) }
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            self.queue.async { self.finish(tag, .failure(CancellationError())) }
        }
    }

    private func finish(_ tag: String, _ result: Result<Data, Error>) {
        pending.removeValue(forKey: tag)?.continuation.resume(with: result)
    }

    private func failAll() {
        for entry in pending.values { entry.continuation.resume(throwing: Self.offline) }
        pending.removeAll()
        handlers.values.forEach { $0.cancel() }
        handlers.removeAll()
    }

    func stop() { queue.sync { shutdown() } }

    private func shutdown() {
        generation = UUID()
        binding = nil
        state = MacRelayStatus()
        allowed.removeAll()
        failAll()
        receive = nil
        if let pipe { writer.async { try? pipe.close() } }
        pipe = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    deinit { shutdown() }
}
