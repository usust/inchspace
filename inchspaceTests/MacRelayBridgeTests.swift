import Darwin
import Foundation
import XCTest
@testable import inchspace

/// Two real bundled WebRTC helpers, ephemeral identities and a private loopback
/// relay. The simulated drive only carries signed announcements and grants.
@MainActor final class MacRelayBridgeTests: XCTestCase {
    private struct Relay {
        let executable: URL
        let config: URL
        let endpoint: MacRelayEndpoint

        // Ask the kernel for ephemeral ports on loopback only. TURN needs both protocols.
        private static func port(excluding other: Int = 0) throws -> Int {
            for _ in 0..<16 {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let tcp = socket(AF_INET, SOCK_STREAM, 0), udp = socket(AF_INET, SOCK_DGRAM, 0)
                defer { if tcp >= 0 { close(tcp) }; if udp >= 0 { close(udp) } }
                let available = withUnsafeMutablePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(tcp, $0, length) == 0 && getsockname(tcp, $0, &length) == 0 && Darwin.bind(udp, $0, length) == 0
                    }
                }
                let port = Int(UInt16(bigEndian: address.sin_port))
                if available, port != other, !(49160...49200).contains(port) { return port }
            }
            throw MacLinkError("无法为本机中继测试分配端口。")
        }

        // An ordinary app build already warmed the Go module cache. Tests must stay offline.
        @concurrent static func build(in root: URL) async throws -> URL {
            if let path = ProcessInfo.processInfo.environment["INCHSPACE_TEST_RELAY"] { return URL(fileURLWithPath: path) }
            let binary = root.appending(path: "relay")
            let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Support/Tools/MacRelay")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.currentDirectoryURL = sources
            process.arguments = ["go", "build", "-trimpath", "-mod=readonly", "-buildvcs=false", "-o", binary.path, "./cmd/relay"]
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
            environment["CGO_ENABLED"] = "0"
            environment["GOOS"] = "darwin"
            environment["GOWORK"] = "off"
            environment["GOPROXY"] = "off"
            environment["GOTOOLCHAIN"] = "local"
            process.environment = environment
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw MacLinkError("未能用本机 Go 缓存构建回环中继测试程序。") }
            return binary
        }

        private static func process(_ executable: URL, arguments: [String]) -> Process {
            let task = Process()
            task.executableURL = executable
            task.arguments = arguments
            task.environment = ["PATH": "/usr/bin:/bin"]
            task.standardInput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            task.standardOutput = FileHandle.nullDevice
            return task
        }

        private static func output(_ executable: URL, _ arguments: [String]) throws -> Data {
            let task = process(executable, arguments: arguments)
            let result = Pipe()
            task.standardOutput = result
            try task.run()
            let bytes = try result.fileHandleForReading.readToEnd()
            task.waitUntilExit()
            guard task.terminationStatus == 0, let bytes else { throw MacLinkError("回环中继测试程序没有返回预期结果。") }
            return bytes
        }

        init(root: URL, executable: URL) throws {
            self.executable = executable
            config = root.appending(path: "config.json")
            let port = try Self.port(), turn = try Self.port(excluding: port)
            let bytes = try Self.output(executable, ["init", "-config", config.path, "-host", "127.0.0.1",
                                                      "-port", String(port), "-turn-port", String(turn)])
            endpoint = try JSONDecoder().decode(MacRelayEndpoint.self, from: bytes)
            guard endpoint.host == "127.0.0.1", endpoint.port == port else { throw MacLinkError("测试必须使用本机回环地址。") }
        }

        func start() throws -> Process {
            let process = Self.process(executable, arguments: ["-config", config.path])
            try process.run()
            return process
        }

        func stop(_ process: Process) {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        func status() throws -> MacRelayDeployment.Details {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(MacRelayDeployment.Details.self, from: Self.output(executable, ["status", "-config", config.path]))
        }
    }

    private struct Mac {
        let id: String
        private let machineName: String
        let folder: URL
        private let identity: MacCloudIdentity
        private let privateRoot: URL
        let drive: MacCloudDrive
        private(set) var session: MacCloudSession!
        let bridge: MacRelayBridge

        init(name: String, root: URL) throws {
            let identity = try MacCloudIdentity()
            self.identity = identity
            id = identity.keys.id
            machineName = name
            folder = root.appending(path: name + " 共享")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            privateRoot = root.appending(path: name)
            try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            drive = MacCloudDrive(root: root.appending(path: "Drive"), account: name, privateRoot: privateRoot, current: { name })
            if let path = ProcessInfo.processInfo.environment["INCHSPACE_TEST_BRIDGE"] {
                bridge = MacRelayBridge(executable: URL(fileURLWithPath: path))
            } else { bridge = MacRelayBridge() }
        }

        mutating func prepare(_ relay: Relay, forced: Bool) throws {
            var options = MacRelayOptions()
            options.mode = forced ? .relay : .automatic
            options.endpoint = try relay.endpoint.credential(for: id)
            session = MacCloudSession(identity: identity, drive: drive, name: machineName, bridge: bridge,
                                      relayOverride: options) { bytes, peer in
                // Exercise the production HPKE assist request/reply path without opening any UI.
                Data(peer.id.utf8) + bytes
            }
        }

        func configure(_ relay: Relay, peer: String?, forced: Bool) throws {
            // Only the test fixture supplies a loopback endpoint to the helper. Production
            // deployment continues to require a public address and a per-device credential.
            bridge.configure(localID: id, endpoint: try relay.endpoint.credential(for: id), forceRelay: forced,
                             peers: peer.map { [$0] } ?? []) { [weak session] bytes, sender in
                await session?.respondLive(bytes, via: sender)
            }
        }

        func sees(_ other: Mac) -> Bool {
            let state = bridge.status
            return state.online && state.peers == [other.id] && state.message == nil
        }
    }

    private func waitFor(_ condition: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw MacLinkError("回环测试超时，等待\(condition)。") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func testP2PFileAndAssistRoundTripsAndReconnect() async throws { try await roundTrip(forceRelay: false) }
    func testForcedTURNFileAndAssistRoundTripsAndReconnect() async throws { try await roundTrip(forceRelay: true) }

    private func roundTrip(forceRelay: Bool) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/MacRelayBridge-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let relay = try await Relay(root: root, executable: Relay.build(in: root))
        var server = try relay.start()
        defer { relay.stop(server) }
        var a = try Mac(name: "A", root: root), b = try Mac(name: "B", root: root)
        defer { a.bridge.stop(); b.bridge.stop() }
        try a.prepare(relay, forced: forceRelay)
        try b.prepare(relay, forced: forceRelay)
        _ = try await a.session.start()
        let initialB = try await b.session.start(), initialA = try await a.session.poll()
        _ = try await a.session.share(a.folder, writable: true, with: XCTUnwrap(initialA.peers.first))
        _ = try await b.session.share(b.folder, writable: true, with: XCTUnwrap(initialB.peers.first))
        let snapshotA = try await a.session.poll(), snapshotB = try await b.session.poll()
        let home = try XCTUnwrap(snapshotA.peers.first), office = try XCTUnwrap(snapshotB.peers.first)
        let homeShare = try XCTUnwrap(home.shares.first), officeShare = try XCTUnwrap(office.shares.first)
        XCTAssertTrue(home.supportsLive && office.supportsLive)
        try a.configure(relay, peer: b.id, forced: forceRelay)
        try b.configure(relay, peer: a.id, forced: forceRelay)
        try await waitFor("两端登录并收到对方的在线状态") { a.sees(b) && b.sees(a) }

        // Binary payloads span both the helper's pipe reader and many ordered SCTP fragments.
        let bytes = Data(repeating: 0xBF, count: 512 * 1024 + 97) + Data(UInt8.min...UInt8.max)
        let upload = MacFileRequest(action: .upload, shareID: homeShare.id, name: "资料.bin", data: bytes)
        let saved = try await a.session.send(upload, to: home, timeout: .seconds(12))
        XCTAssertNil(saved.error)
        XCTAssertEqual(try Data(contentsOf: b.folder.appending(path: "资料.bin")), bytes)
        let list = try await a.session.send(.init(action: .list, shareID: homeShare.id), to: home, timeout: .seconds(12))
        let file = try XCTUnwrap(list.entries.first)
        let download = MacFileRequest(action: .download, shareID: homeShare.id, path: [file.name], revision: file.revision)
        let copy = try await a.session.send(download, to: home, timeout: .seconds(12))
        XCTAssertEqual(copy.data, bytes)
        let assist = try await b.session.assistRequest(bytes, to: office)
        XCTAssertEqual(assist, Data(b.id.utf8) + bytes)
        let route = forceRelay ? "relay" : "p2p"
        XCTAssertEqual(a.bridge.status.routes[b.id], route)
        XCTAssertEqual(b.bridge.status.routes[a.id], route)
        let pathA = await a.session.snapshot.paths[b.id], pathB = await b.session.snapshot.paths[a.id]
        XCTAssertEqual(pathA, forceRelay ? "私有中继" : "WebRTC 直连")
        XCTAssertEqual(pathB, pathA)
        let stats = try relay.status()
        XCTAssertEqual(stats.online, 2)
        if forceRelay {
            XCTAssertGreaterThanOrEqual(stats.allocations, 2)
            XCTAssertGreaterThanOrEqual(stats.tx, UInt64(bytes.count * 4))
            XCTAssertGreaterThanOrEqual(stats.rx, stats.tx)
        }

        relay.stop(server)
        try await waitFor("信令断线并清除路由") {
            [a.bridge.status, b.bridge.status].allSatisfy { !$0.online && $0.peers.isEmpty && $0.routes.isEmpty && $0.message != nil }
        }
        do {
            _ = try await a.session.assistRequest(Data([0]), to: home)
            XCTFail("Disconnected assistance must not be spooled to Drive")
        } catch { XCTAssertTrue(error is MacLinkError) }
        server = try relay.start()
        try await waitFor("两个客户端自动重连") { a.sees(b) && b.sees(a) }
        let reverse = MacFileRequest(action: .upload, shareID: officeShare.id, name: "另一端.bin", data: bytes)
        let result = try await b.session.send(reverse, to: office, timeout: .seconds(12))
        XCTAssertNil(result.error)
        XCTAssertEqual(try Data(contentsOf: a.folder.appending(path: "另一端.bin")), bytes)
        let reverseAssist = try await a.session.assistRequest(Data([1, 0, 255]), to: home)
        XCTAssertEqual(reverseAssist, Data(a.id.utf8) + Data([1, 0, 255]))
        XCTAssertEqual(a.bridge.status.routes[b.id], route)
        XCTAssertEqual(b.bridge.status.routes[a.id], route)

        try a.configure(relay, peer: nil, forced: forceRelay)
        try await waitFor("撤销后双方关闭通道") { a.bridge.status.routes.isEmpty && b.bridge.status.routes.isEmpty }
        do {
            _ = try await a.session.assistRequest(Data([2]), to: home)
            XCTFail("A revoked peer must not be contacted")
        } catch { XCTAssertTrue(error is MacLinkError) }
        XCTAssertTrue(try a.drive.names().allSatisfy { $0.hasSuffix(".inchpeer") })
        await a.session.stop(withdraw: false)
        await b.session.stop(withdraw: false)
        XCTAssertEqual(a.bridge.status, MacRelayStatus())
        XCTAssertEqual(b.bridge.status, MacRelayStatus())
    }
}
