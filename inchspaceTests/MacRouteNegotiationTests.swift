import CryptoKit
import Foundation
import XCTest
@testable import inchspace

final class MacRouteNegotiationTests: XCTestCase {
    private struct TestIdentity {
        let signing: Curve25519.Signing.PrivateKey
        let agreement: Curve25519.KeyAgreement.PrivateKey
        let identity: MacCloudIdentity

        init() throws {
            signing = Curve25519.Signing.PrivateKey()
            agreement = Curve25519.KeyAgreement.PrivateKey()
            identity = try MacCloudIdentity(raw: signing.rawRepresentation + agreement.rawRepresentation)
        }
    }

    private struct SignedAnnouncement: Codable {
        let body: Data
        let signature: Data
    }

    private struct AnnouncementBody: Codable {
        let keys: MacPeerKeys
        let name: String
        let localHost: String?
        let date: Date
        let permissions: [String: Data]
        let tickets: [String: Data]?
        var routes: [String: Data]?
        let live: Bool?
    }

    private struct FutureRoute: Encodable {
        let version: Int
        let transports: [String]
        let mode: String
        let extensionField: Bool
    }

    private func binaryPlist<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    private func signedAnnouncement(_ identity: TestIdentity, name: String = "书房的 Mac",
                                    routes: [String: Data]? = nil, date: Date = Date()) throws -> Data {
        let body = try binaryPlist(AnnouncementBody(keys: identity.identity.keys, name: name, localHost: nil,
                                                    date: date, permissions: [:], tickets: nil,
                                                    routes: routes, live: true))
        let signature = try identity.signing.signature(for: body)
        return try binaryPlist(SignedAnnouncement(body: body, signature: signature))
    }

    private func announcementBody(_ data: Data) throws -> AnnouncementBody {
        let signed = try PropertyListDecoder().decode(SignedAnnouncement.self, from: data)
        return try PropertyListDecoder().decode(AnnouncementBody.self, from: signed.body)
    }

    func testRouteAdvertisementRoundTripsAndDefaultsMissingCurrentFields() throws {
        let full = MacRouteAdvertisement(transports: [.local, .relay], mode: .automatic,
                                         relayConfigured: true, relayOnline: true,
                                         operationQuery: true, blocked: true)
        let decoded = try PropertyListDecoder().decode(MacRouteAdvertisement.self,
                                                       from: PropertyListEncoder().encode(full))
        XCTAssertEqual(decoded, full)
        XCTAssertTrue(decoded.isSupported)

        let partial = try PropertyListSerialization.data(
            fromPropertyList: ["version": MacRouteAdvertisement.currentVersion], format: .binary, options: 0)
        let defaults = try PropertyListDecoder().decode(MacRouteAdvertisement.self, from: partial)
        XCTAssertEqual(defaults, MacRouteAdvertisement())
        XCTAssertTrue(defaults.isSupported)
        XCTAssertEqual(defaults.mode, .automatic)
        XCTAssertTrue(defaults.transports.isEmpty)
        XCTAssertFalse(defaults.relayConfigured)
        XCTAssertFalse(defaults.relayOnline)
        XCTAssertFalse(defaults.operationQuery)
        XCTAssertFalse(defaults.blocked)

        XCTAssertThrowsError(try PropertyListDecoder().decode(
            MacRouteAdvertisement.self,
            from: PropertyListSerialization.data(fromPropertyList: ["blocked": true], format: .binary, options: 0)
        ))
    }

    func testFutureRouteVersionAndLegacyAnnouncementSafelyDegrade() throws {
        let office = try TestIdentity(), home = try TestIdentity()
        let now = Date()
        let future = FutureRoute(version: MacRouteAdvertisement.currentVersion + 1,
                                 transports: ["future-transport"], mode: "future-mode", extensionField: true)
        let sealed = try office.identity.seal(future, kind: .route, to: home.identity.keys, id: UUID())
        let futureAnnouncement = try signedAnnouncement(office, routes: [home.identity.keys.id: sealed], date: now)
        let futurePeer = try home.identity.peer(futureAnnouncement, expectedID: office.identity.keys.id, now: now)
        XCTAssertNil(futurePeer.route)
        XCTAssertFalse(futurePeer.supportsOperationQuery)
        XCTAssertTrue(futurePeer.supportsLive)

        let legacy = try signedAnnouncement(office, date: now)
        let legacyBody = try announcementBody(legacy)
        XCTAssertNil(legacyBody.routes)
        let legacyPeer = try home.identity.peer(legacy, expectedID: office.identity.keys.id, now: now)
        XCTAssertNil(legacyPeer.route)
        XCTAssertFalse(legacyPeer.supportsOperationQuery)
        XCTAssertTrue(legacyPeer.supportsLive)
    }

    func testRecipientOnlyRouteAnnouncementRejectsOtherIdentitiesIDsAndKinds() throws {
        let office = try TestIdentity(), home = try TestIdentity(), other = try TestIdentity()
        let route = MacRouteAdvertisement(transports: [.local, .relay, .cloud],
                                          mode: .automatic, relayConfigured: true,
                                          relayOnline: true, operationQuery: true, blocked: false)
        let announcement = try office.identity.announce(
            name: office.identity.keys.shortID, at: Date(), grants: [],
            routes: [(home.identity.keys, route)])
        let routeData = try XCTUnwrap(announcementBody(announcement).routes?[home.identity.keys.id])
        let packet = try MacCloudPacket.decode(routeData)

        XCTAssertEqual(try home.identity.open(MacRouteAdvertisement.self, packet: packet, kind: .route,
                                              from: office.identity.keys, id: packet.id), route)
        XCTAssertThrowsError(try other.identity.open(MacRouteAdvertisement.self, packet: packet, kind: .route,
                                                     from: office.identity.keys, id: packet.id))
        XCTAssertThrowsError(try office.identity.open(MacRouteAdvertisement.self, packet: packet, kind: .route,
                                                      from: office.identity.keys, id: packet.id))
        XCTAssertThrowsError(try home.identity.open(MacRouteAdvertisement.self, packet: packet, kind: .reply,
                                                    from: office.identity.keys, id: packet.id))

        let otherID = UUID()
        let rebound = MacCloudPacket(from: packet.from, id: otherID, encapsulatedKey: packet.encapsulatedKey,
                                     ciphertext: packet.ciphertext, purpose: .route)
        XCTAssertThrowsError(try home.identity.open(MacRouteAdvertisement.self, packet: rebound, kind: .route,
                                                    from: office.identity.keys, id: otherID))

        let peerForOther = try other.identity.peer(announcement, expectedID: office.identity.keys.id, now: Date())
        XCTAssertNil(peerForOther.route)
        var swapped = try announcementBody(announcement)
        swapped.routes = [other.identity.keys.id: routeData]
        let swappedBody = try binaryPlist(swapped)
        let swappedAnnouncement = try binaryPlist(SignedAnnouncement(
            body: swappedBody, signature: try office.signing.signature(for: swappedBody)))
        let swappedPeer = try other.identity.peer(swappedAnnouncement,
                                                  expectedID: office.identity.keys.id, now: Date())
        XCTAssertNil(swappedPeer.route)
    }

    func testRouteAnnouncementSignatureCoversCiphertextAndRejectsTampering() throws {
        let office = try TestIdentity(), home = try TestIdentity()
        let now = Date()
        let route = MacRouteAdvertisement(transports: [.local], mode: .local)
        let announcement = try office.identity.announce(
            name: office.identity.keys.shortID, at: now, grants: [],
            routes: [(home.identity.keys, route)])
        let signed = try PropertyListDecoder().decode(SignedAnnouncement.self, from: announcement)
        var signature = signed.signature
        signature[0] ^= 0xff
        let badSignature = try binaryPlist(SignedAnnouncement(body: signed.body, signature: signature))
        XCTAssertThrowsError(try home.identity.peer(badSignature,
                                                    expectedID: office.identity.keys.id, now: now))

        var body = try PropertyListDecoder().decode(AnnouncementBody.self, from: signed.body)
        var ciphertext = try XCTUnwrap(body.routes?[home.identity.keys.id])
        ciphertext[ciphertext.count - 1] ^= 0x01
        body.routes = [home.identity.keys.id: ciphertext]
        let tamperedBody = try binaryPlist(body)
        let badRoute = try binaryPlist(SignedAnnouncement(body: tamperedBody, signature: signed.signature))
        XCTAssertThrowsError(try home.identity.peer(badRoute,
                                                    expectedID: office.identity.keys.id, now: now))
    }

    func testLocalAndPeerRelayBlocksHaveDistinctDiagnosticReasons() {
        let local = MacLinkError("本机限制", code: .blockedLocally).diagnosticReason
        let peer = MacLinkError("对方限制", code: .blockedByPeer).diagnosticReason
        XCTAssertEqual(local, "本机已限制此设备使用私有中继。")
        XCTAssertEqual(peer, "对方限制了本机的连接。")
        XCTAssertNotEqual(local, peer)
    }
}
