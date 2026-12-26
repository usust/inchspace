import Foundation
import Network
import XCTest
@testable import inchspace

@MainActor
final class MacNearbyChannelTests: XCTestCase {
    private let id = String(repeating: "a0b1", count: 16)
    private let envelope = Data("bplist00".utf8) + Data([2, 3, 0, 4])

    private func start(idleSeconds: Double = 5, handle: @escaping MacNearbyChannel.Handler) async throws -> MacNearbyChannel {
        // The test listener has no Bonjour registration and binds only the loopback address and interface.
        let channel = MacNearbyChannel(loopbackOnly: true, idleSeconds: idleSeconds)
        addTeardownBlock { channel.stop() }
        channel.start(id: id, handle: handle)
        for _ in 0..<200 where channel.loopbackPort == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(channel.loopbackPort)
        return channel
    }

    func testNamesAndDestinationsAreRestrictedToLocalPeers() {
        XCTAssertEqual(MacNearbyChannel.serviceName(id), "inch-" + id.prefix(32))
        for invalid in ["", String(id.dropLast()), id.uppercased(), id + ".local", String(repeating: "z", count: 64)] {
            XCTAssertNil(MacNearbyChannel.serviceName(invalid))
        }
        func allows(_ host: String, loopback: Bool = false) -> Bool {
            MacNearbyChannel.permits(.hostPort(host: .init(host), port: .any), loopbackOnly: loopback)
        }
        for local in ["10.1.2.3", "192.168.0.1", "172.16.1.1", "169.254.0.2", "fd00::1", "fe80::1"] {
            XCTAssertTrue(allows(local), local)
            XCTAssertFalse(allows(local, loopback: true), local)
        }
        for other in ["203.0.113.8", "2001:db8::8", "127.0.0.1", "::1", "mac.local", "224.0.0.251"] {
            XCTAssertFalse(allows(other), other)
        }
        XCTAssertTrue(allows("127.0.0.1", loopback: true))
    }

    func testSealedMultiChunkRoundTripAndRejectUnexpectedReply() async throws {
        let sender = try MacCloudIdentity(), receiver = try MacCloudIdentity()
        let token = UUID()
        let request = MacFileRequest(action: .upload, shareID: UUID(), name: "资料.bin", data: Data(repeating: 0x81, count: 2 * 1024 * 1024))
        let reply = MacFileReply(data: Data(repeating: 0xa3, count: 1_500_000))
        let channel = try await start { data in
            guard let packet = try? MacCloudPacket.decode(data) else { return Data("plain text".utf8) }
            let received = try? receiver.open(MacFileRequest.self, packet: packet, kind: .call, from: sender.keys, id: token)
            guard received == request else { return nil }
            return try? receiver.seal(reply, kind: .reply, to: sender.keys, id: token)
        }
        let sealed = try sender.seal(request, kind: .call, to: receiver.keys, id: token)
        let packet = try await MacCloudPacket.decode(channel.exchange(sealed, peerID: receiver.keys.id))
        XCTAssertEqual(try sender.open(MacFileReply.self, packet: packet, kind: .reply, from: receiver.keys, id: token), reply)
        do {
            _ = try await channel.exchange(envelope, peerID: id)
            XCTFail("Unexpected reply should be discarded")
        } catch { XCTAssertTrue(error is MacLinkError) }
    }

    func testInvalidInputsAndIncompleteFramesNeverReachHandler() async throws {
        let channel = try await start(idleSeconds: 0.3) { _ in XCTFail("Invalid frame reached handler"); return nil }
        for input in [Data(), Data("unsealed request".utf8)] {
            do {
                _ = try await channel.exchange(input, peerID: id)
                XCTFail("Invalid input should fail locally")
            } catch { XCTAssertTrue(error is MacLinkError) }
        }
        let port = try XCTUnwrap(channel.loopbackPort)
        for frame in [Data([0, 0, 0, 0]), Data([2, 64, 0, 1]), Data([0, 0, 0, 8]) + Data("plaintext".utf8), Data([0, 0, 0])] {
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            let client = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
            defer { client.cancel() }
            let rejected = expectation(description: "Connection closed without reply")
            client.start(queue: .global())
            client.send(content: frame, completion: .contentProcessed { error in XCTAssertNil(error) })
            client.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, ended, error in
                XCTAssertTrue(data?.isEmpty != false && (ended || error != nil))
                rejected.fulfill()
            }
            await fulfillment(of: [rejected], timeout: 3)
        }
    }

    func testCancellationAndStopDoNotLeavePendingRequests() async throws {
        for stop in [false, true] {
            let arrived = expectation(description: "Local handler received the frame")
            let channel = try await start { _ in
                arrived.fulfill()
                try? await Task.sleep(for: .seconds(8))
                return nil
            }
            let task = Task { try await channel.exchange(envelope, peerID: id) }
            await fulfillment(of: [arrived], timeout: 3)
            if stop { channel.stop() } else { task.cancel() }
            do {
                _ = try await task.value
                XCTFail("Cancelled connection returned a response")
            } catch { XCTAssertTrue(error is CancellationError) }
            channel.stop()
            XCTAssertNil(channel.loopbackPort)
        }
    }
}
