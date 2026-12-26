import AppKit
import XCTest
@testable import inchspace

@MainActor final class MacAssistTests: XCTestCase {
    private let first = MacAssistDisplay(id: 4, name: "内建显示器")
    private let second = MacAssistDisplay(id: 7, name: "工作台")
    // XCTest can create a fixture minutes before the suite executes.
    // All requests in one scenario share a simulated wall clock.
    private let invitation = MacAssistRequest(kind: .invite, session: UUID(), sequence: 1, issued: Date(timeIntervalSince1970: 1_800_000_000))
    private let peerID = "peer-a"
    private var now: Date { invitation.issued }

    func testAutomaticQualityRespondsToSustainedFrameDelays() {
        var quality = MacAssistAdaptiveQuality()
        quality.observe(.seconds(1))
        XCTAssertEqual(quality.current, .balanced)
        for _ in 0..<3 { quality.observe(.milliseconds(500)) }
        XCTAssertEqual(quality.current, .economy)
        for _ in 0..<36 { quality.observe(.milliseconds(95)) }
        XCTAssertEqual(quality.current, .detailed)
        for _ in 0..<3 { quality.observe(.milliseconds(450)) }
        XCTAssertEqual(quality.current, .balanced)
    }

    private func session() throws -> MacAssistSession {
        try MacAssistSession(invitation, peerID: peerID, now: now, uptime: 0)
    }

    func testInviteRequiresFreshRequestAndPollNeverGrantsAccess() throws {
        XCTAssertThrowsError(try MacAssistSession(invitation, peerID: peerID, now: now.addingTimeInterval(16), uptime: 0))
        var host = try session()
        let frame = MacAssistRequest(kind: .frame, session: invitation.session, sequence: 2, issued: now, token: UUID(), display: first.id)
        XCTAssertThrowsError(try host.accept(frame, peerID: peerID, now: now, uptime: 1))
        for sequence in 2...50 {
            let poll = MacAssistRequest(kind: .poll, session: invitation.session, sequence: sequence, issued: now)
            try host.accept(poll, peerID: peerID, now: now, uptime: Double(sequence - 1))
            XCTAssertNil(host.grant)
        }
        XCTAssertTrue(host.expired(at: 50))
        XCTAssertThrowsError(try host.approve(.init(mode: .view, displays: [first], token: UUID()), uptime: 50))
    }

    func testViewOnlyBindingRejectsOtherPeersOtherScreensAndReplays() throws {
        var host = try session()
        let grant = MacAssistGrant(mode: .view, displays: [first], token: UUID())
        try host.approve(grant, uptime: 1)
        XCTAssertThrowsError(try host.approve(.init(mode: .control, displays: [first], token: UUID()), uptime: 1))
        var frame = MacAssistRequest(kind: .frame, session: invitation.session, sequence: 2, issued: now, token: UUID(), display: first.id)
        XCTAssertThrowsError(try host.accept(frame, peerID: peerID, now: now, uptime: 2))
        frame.token = grant.token
        XCTAssertThrowsError(try host.accept(frame, peerID: "peer-b", now: now, uptime: 2))
        frame.display = second.id
        XCTAssertThrowsError(try host.accept(frame, peerID: peerID, now: now, uptime: 2))
        frame.display = first.id
        try host.accept(frame, peerID: peerID, now: now, uptime: 2)
        try host.finishFrame(frame, uptime: 2.2)
        XCTAssertThrowsError(try host.accept(frame, peerID: peerID, now: now, uptime: 3))
        var control = MacAssistRequest(kind: .frame, session: invitation.session, sequence: 3, issued: now, token: grant.token,
                                       display: first.id, controlling: true, events: [.init(kind: .keyDown, code: 36)])
        XCTAssertThrowsError(try host.accept(control, peerID: peerID, now: now, uptime: 3))
        control.controlling = false
        XCTAssertThrowsError(try host.accept(control, peerID: peerID, now: now, uptime: 3))
        XCTAssertEqual(host.sequence, 2)
        XCTAssertTrue(host.expired(at: 10))
    }

    func testControlRequiresPreviousFrameAndCannotFinishAfterStop() throws {
        var host = try session()
        let grant = MacAssistGrant(mode: .control, displays: [first, second], token: UUID())
        try host.approve(grant, uptime: 1)
        let move = MacAssistEvent(kind: .move, x: 0.25, y: 0.65)
        var initial = MacAssistRequest(kind: .frame, session: invitation.session, sequence: 2, issued: now, token: grant.token,
                                       display: first.id, controlling: true, events: [move])
        XCTAssertThrowsError(try host.accept(initial, peerID: peerID, now: now, uptime: 2))
        initial.events = []
        try host.accept(initial, peerID: peerID, now: now, uptime: 2)
        var next = MacAssistRequest(kind: .frame, session: invitation.session, sequence: 3, issued: now, token: grant.token,
                                    display: first.id, controlling: true, events: [move])
        XCTAssertThrowsError(try host.accept(next, peerID: peerID, now: now, uptime: 2.1))
        try host.finishFrame(initial, uptime: 2.2)
        next.display = second.id
        XCTAssertThrowsError(try host.accept(next, peerID: peerID, now: now, uptime: 2.3))
        next.display = first.id
        XCTAssertThrowsError(try host.accept(next, peerID: peerID, now: now, uptime: 4.5))
        try host.accept(next, peerID: peerID, now: now, uptime: 2.4)
        let stop = MacAssistRequest(kind: .end, session: invitation.session, sequence: 4, issued: now)
        try host.accept(stop, peerID: peerID, now: now, uptime: 2.5)
        XCTAssertThrowsError(try host.finishFrame(next, uptime: 2.6))
    }

    func testEventTextAndReplyLimits() throws {
        XCTAssertFalse(MacAssistEvent(kind: .move, x: .nan).valid)
        XCTAssertFalse(MacAssistEvent(kind: .move, y: 1.01).valid)
        XCTAssertFalse(MacAssistEvent(kind: .scroll, dy: .max).valid)
        XCTAssertFalse(MacAssistEvent(kind: .down, code: 2).valid)
        XCTAssertFalse(MacAssistEvent(kind: .keyDown, code: 63).valid)
        XCTAssertFalse(MacAssistEvent(kind: .keyDown, flags: .max).valid)
        var frame = MacAssistRequest(kind: .frame, session: invitation.session, sequence: 3, issued: now, token: UUID(),
                                     display: first.id, controlling: true)
        frame.events = Array(repeating: .init(kind: .move), count: MacAssistRequest.maxEvents + 1)
        XCTAssertFalse(frame.valid(at: now))
        frame.events.removeLast()
        frame.text = String(repeating: "字", count: MacAssistRequest.maxText)
        XCTAssertFalse(frame.valid(at: now))
        frame.text = "剪贴板文本"
        XCTAssertTrue(frame.valid(at: now))
        XCTAssertFalse(MacAssistReply(frame, .approved).matches(frame))
        XCTAssertFalse(MacAssistReply(frame, .frame, image: Data(count: MacAssistReply.maxImage + 1)).matches(frame))
        XCTAssertFalse(MacAssistReply(invitation, .waiting).matches(frame))
        XCTAssertTrue(MacAssistReply(frame, .frame, image: Data([1]), text: "确认").matches(frame))
        XCTAssertFalse(MacAssistGrant(mode: .view, displays: [first, first], token: UUID()).valid)
    }

    func testScalingAndPointerMappingWithOffsetPortraitDisplay() {
        let bounds = CGRect(x: -1080, y: -300, width: 1080, height: 1920)
        XCTAssertEqual(MacAssistQuality.balanced.size(for: bounds.size), .init(width: 720, height: 1280))
        XCTAssertEqual(MacAssistEvent(kind: .move, x: 0.5, y: 0.5).point(in: bounds), .init(x: -540, y: 660))
        XCTAssertEqual(MacAssistEvent(kind: .move, x: 1, y: 1).point(in: bounds), .init(x: -1, y: 1619))
        let area = MacAssistImageView.imageRect(.init(width: 800, height: 400), in: .init(x: 0, y: 0, width: 1000, height: 800))
        XCTAssertEqual(area, CGRect(x: 0, y: 150, width: 1000, height: 500))
        XCTAssertFalse(area.contains(.init(x: 500, y: 10)))
    }

    private func jpeg(width: Int = 24) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(.init(x: 0, y: 0, width: width, height: 12))
        return try MacAssistJPEG.encode(XCTUnwrap(context.makeImage()), quality: .balanced)
    }

    func testOnlyCappedJPEGImagesAreDecoded() throws {
        XCTAssertEqual(try MacAssistJPEG.decode(jpeg()).width, 24)
        XCTAssertThrowsError(try MacAssistJPEG.decode(jpeg(width: 1921)))
        XCTAssertThrowsError(try MacAssistJPEG.decode(Data([1, 2, 3])))
    }

    func testViewerUsesSingleRequestAtATimeAndDiscardsFrameAndClipboardOnClose() async throws {
        let peer = MacCloudPeer(keys: .init(signing: Data([3]), agreement: Data([4])), name: "另一台 Mac", seen: now, shares: [])
        let grant = MacAssistGrant(mode: .view, displays: [first], token: UUID())
        let bytes = try jpeg()
        var requests = [MacAssistRequest]()
        var inFlight = false
        let viewer = MacAssistViewer(peer: peer) { data in
            XCTAssertFalse(inFlight)
            inFlight = true
            defer { inFlight = false }
            let request = try PropertyListDecoder().decode(MacAssistRequest.self, from: data)
            requests.append(request)
            let reply: MacAssistReply
            switch request.kind {
            case .invite: reply = .init(request, .waiting)
            case .poll: reply = .init(request, .approved, grant: grant)
            case .frame: reply = .init(request, .frame, image: bytes, text: "对方手动发送的文本")
            case .end: reply = .init(request, .closed)
            }
            return try PropertyListEncoder().encode(reply)
        }
        viewer.start()
        defer { viewer.close() }
        let deadline = ContinuousClock.now + .seconds(4)
        while viewer.image == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(viewer.image?.width, 24)
        XCTAssertEqual(viewer.clipboard.incoming, "对方手动发送的文本")
        XCTAssertFalse(viewer.controlling)
        viewer.close()
        XCTAssertNil(viewer.image)
        XCTAssertNil(viewer.clipboard.incoming)
        while requests.last?.kind != .end && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(Array(requests.prefix(3)).map(\.kind), [.invite, .poll, .frame])
        XCTAssertEqual(requests.last?.kind, .end)
        XCTAssertEqual(requests.first { $0.kind == .frame }?.token, grant.token)
        XCTAssertTrue(requests.allSatisfy { !$0.controlling && $0.events.isEmpty && $0.text == nil })
        XCTAssertEqual(Set(requests.map(\.session)).count, 1)
    }
}
