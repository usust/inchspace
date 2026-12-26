import Foundation
import Network

/// One sealed request and one sealed reply per TCP connection. A Bonjour name is only a
/// routing hint. The owner authenticates both envelopes and deduplicates cloud retries.
nonisolated final class MacNearbyChannel: @unchecked Sendable {
    typealias Handler = @Sendable (Data) async -> Data?
    private static let serviceType = "_inchspace._tcp"
    private static let unavailable = MacLinkError("无法与另一台 Mac 建立局域网连接。")

    // All listener and session state, including cancellation and timeouts, lives on this queue.
    private let queue = DispatchQueue(label: "vip.lylab.inchspace.mac-link.nearby", qos: .userInitiated)
    private let loopbackOnly: Bool
    private let idleSeconds: Double
    private var listener: NWListener?
    private var sessions = [UUID: Session]()

    init(loopbackOnly: Bool = false, idleSeconds: Double = 10) {
        self.loopbackOnly = loopbackOnly
        self.idleSeconds = idleSeconds
    }

    static func serviceName(_ id: String) -> String? {
        guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return "inch-" + id.prefix(32)
    }

    static func permits(_ endpoint: NWEndpoint?, loopbackOnly: Bool) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let ip):
            if loopbackOnly { return ip.isLoopback }
            switch (ip.rawValue[0], ip.rawValue[1]) {
            case (10, _), (172, 16...31), (192, 168), (169, 254): return true
            default: return false
            }
        case .ipv6(let ip): return loopbackOnly ? ip.isLoopback : (ip.isLinkLocal || ip.isUniqueLocal)
        default: return false
        }
    }

    private func parameters() -> NWParameters {
        let options = NWParameters.tcp
        options.acceptLocalOnly = true
        options.preferNoProxies = true
        (options.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.hopLimit = 1
        if loopbackOnly { options.requiredInterfaceType = .loopback }
        return options
    }

    func start(id: String, handle: @escaping Handler) {
        queue.async { [self] in
            self.closeAll()
            guard let name = Self.serviceName(id) else { return }
            let parameters = self.parameters()
            if self.loopbackOnly { parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any) }
            guard let listener = try? NWListener(using: parameters) else { return }
            if !self.loopbackOnly {
                var service = NWListener.Service(name: name, type: Self.serviceType, domain: "local.")
                service.noAutoRename = true
                listener.service = service
            }
            self.listener = listener
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener, self.sessions.count < 4 else {
                    connection.cancel()
                    return
                }
                self.run(Session(connection, queue: self.queue, idleSeconds: self.idleSeconds, timeout: 90), handler: handle)
            }
            listener.start(queue: self.queue)
        }
    }

    func stop() { queue.async { self.closeAll() } }

    private func closeAll() {
        listener?.cancel()
        listener = nil
        for session in sessions.values { session.cancel() }
    }

    deinit {
        listener?.cancel()
        queue.async { [sessions] in sessions.values.forEach { $0.cancel() } }
    }

    var loopbackPort: NWEndpoint.Port? {
        queue.sync { loopbackOnly && listener?.state == .ready ? listener?.port : nil }
    }

    func exchange(_ data: Data, peerID: String, timeout: TimeInterval = 90) async throws -> Data {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0, let name = Self.serviceName(peerID), Self.valid(data) else {
            throw Self.unavailable
        }
        let endpoint: NWEndpoint
        if loopbackOnly {
            guard let port = loopbackPort else { throw Self.unavailable }
            endpoint = .hostPort(host: .ipv4(.loopback), port: port)
        } else {
            endpoint = .service(name: name, type: Self.serviceType, domain: "local.", interface: nil)
        }
        let session = Session(NWConnection(to: endpoint, using: parameters()), queue: queue,
                              idleSeconds: idleSeconds, timeout: timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !session.finished else { return continuation.resume(throwing: CancellationError()) }
                    guard self.listener != nil, self.sessions.count < 6 else { return continuation.resume(throwing: Self.unavailable) }
                    self.run(session, request: data, continuation: continuation)
                }
            }
        } onCancel: { [queue] in queue.async { session.cancel() } }
    }

    private func run(_ session: Session, request: Data? = nil, handler: Handler? = nil,
                     continuation: CheckedContinuation<Data, Error>? = nil) {
        let id = UUID()
        sessions[id] = session
        session.start(request: request, handler: handler) { [weak self] result in
            self?.sessions[id] = nil
            continuation?.resume(with: result)
        }
    }

    private static func valid(_ data: Data) -> Bool {
        data.count <= MacCloudPacket.maxSize && data.starts(with: "bplist00".utf8)
    }

    private final class Session: @unchecked Sendable {
        private let connection: NWConnection
        private let queue: DispatchQueue
        private let timer: DispatchSourceTimer
        private let idleSeconds: Double
        private let deadline: DispatchTime
        private var onFinish: ((Result<Data, Error>) -> Void)?
        private var worker: Task<Void, Never>?
        private var connected = false
        private var buffer = Data()
        private(set) var finished = false

        init(_ connection: NWConnection, queue: DispatchQueue, idleSeconds: Double, timeout: TimeInterval) {
            self.connection = connection
            self.queue = queue
            self.idleSeconds = idleSeconds
            deadline = .now() + timeout
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.activate()
        }

        func start(request: Data?, handler: Handler?, onFinish: @escaping (Result<Data, Error>) -> Void) {
            self.onFinish = onFinish
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if self.deadline <= .now() {
                    self.finish(.failure(MacLinkError("局域网连接超时。", code: .timeout)))
                } else {
                    self.fail()
                }
            }
            timer.schedule(deadline: min(.now() + 2, deadline))
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.finished else { return }
                switch state {
                case .ready:
                    guard !self.connected else { return }
                    self.connected = true
                    guard MacNearbyChannel.permits(self.connection.currentPath?.remoteEndpoint,
                                                    loopbackOnly: self.connection.parameters.requiredInterfaceType == .loopback) else {
                        return self.fail()
                    }
                    self.resetTimeout()
                    if let request { self.send(request, offset: 0, isReply: false) }
                    else { self.receive(length: nil, handler: handler) }
                case .failed, .cancelled: self.fail()
                default: break
                }
            }
            connection.start(queue: queue)
        }

        private func resetTimeout() {
            timer.schedule(deadline: min(.now() + idleSeconds, deadline))
        }

        // A network-order length is checked before accumulating any body. Bound each I/O
        // operation to avoid allocating a full frame for a client that only sent a header.
        private func receive(length: Int?, handler: Handler?) {
            let remaining = (length ?? 4) - buffer.count
            connection.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 512 * 1024)) { [weak self] part, _, _, error in
                guard let self, !self.finished else { return }
                guard error == nil, let part, !part.isEmpty else { return self.fail() }
                self.resetTimeout()
                self.buffer.append(part)
                if length != nil, self.buffer.count >= 8, !self.buffer.starts(with: "bplist00".utf8) { return self.fail() }
                if part.count < remaining { return self.receive(length: length, handler: handler) }
                guard length != nil else {
                    let count = self.buffer.reduce(0) { ($0 << 8) | Int($1) }
                    guard (8...MacCloudPacket.maxSize).contains(count) else { return self.fail() }
                    self.buffer = Data()
                    return self.receive(length: count, handler: handler)
                }
                let envelope = self.buffer
                self.buffer = Data()
                guard MacNearbyChannel.valid(envelope) else { return self.fail() }
                guard let handler else { return self.finish(.success(envelope)) }
                self.worker = Task { [weak self, queue = self.queue] in
                    guard !Task.isCancelled else { return }
                    let reply = await handler(envelope)
                    queue.async { [weak self] in
                        guard let self, !self.finished else { return }
                        guard let reply, MacNearbyChannel.valid(reply) else { return self.fail() }
                        self.send(reply, offset: 0, isReply: true)
                    }
                }
            }
        }

        private func send(_ data: Data, offset: Int, isReply: Bool) {
            let end = min(offset + 512 * 1024, data.count)
            var chunk = Data()
            if offset == 0 {
                withUnsafeBytes(of: UInt32(data.count).bigEndian) { chunk.append(contentsOf: $0) }
            }
            chunk.append(data[data.startIndex + offset..<data.startIndex + end])
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self, !self.finished else { return }
                guard error == nil else { return self.fail() }
                self.resetTimeout()
                if end < data.count { return self.send(data, offset: end, isReply: isReply) }
                if isReply { self.finish(.success(Data())) }
                else { self.receive(length: nil, handler: nil) }
            })
        }

        func cancel() { finish(.failure(CancellationError())) }
        private func fail() { finish(.failure(unavailable)) }

        private func finish(_ result: Result<Data, Error>) {
            guard !finished else { return }
            finished = true
            timer.cancel()
            worker?.cancel()
            connection.cancel()
            onFinish?(result)
            onFinish = nil
        }
    }
}
