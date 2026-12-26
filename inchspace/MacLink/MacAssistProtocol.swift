import CoreGraphics
import Foundation

/// These messages travel inside the authenticated live connection, never through the file inbox.
nonisolated enum MacAssistQuality: String, Codable, Sendable, CaseIterable {
    case economy = "流畅", balanced = "均衡", detailed = "清晰"

    var longSide: Int {
        switch self { case .economy: 800; case .balanced: 1280; case .detailed: 1920 }
    }

    var compression: Double {
        switch self { case .economy: 0.45; case .balanced: 0.65; case .detailed: 0.82 }
    }

    func size(for source: CGSize) -> CGSize {
        let scale = min(2, CGFloat(longSide) / max(1, source.width, source.height))
        return CGSize(width: max(1, (source.width * scale).rounded()), height: max(1, (source.height * scale).rounded()))
    }
}

nonisolated struct MacAssistDisplay: Codable, Identifiable, Equatable, Sendable {
    let id: UInt32
    let name: String
}

nonisolated struct MacAssistGrant: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable { case view, control }
    let mode: Mode
    let displays: [MacAssistDisplay]
    let token: UUID

    var valid: Bool {
        (1...32).contains(displays.count) && Set(displays.map(\.id)).count == displays.count &&
        displays.allSatisfy { $0.id != 0 && MacCloudIdentity.validLabel($0.name) }
    }
}

nonisolated struct MacAssistEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case move, down, up, scroll, keyDown, keyUp }
    let kind: Kind
    var x: Double = 0
    var y: Double = 0
    var code: UInt16 = 0
    var flags: UInt64 = 0
    var dx: Int32 = 0
    var dy: Int32 = 0
    var clicks: Int = 1

    // Only shift, control, option and command are transferred, never global system event flags.
    static let allowedFlags: UInt64 = 0x001E0000
    var valid: Bool {
        guard (0...1).contains(x), (0...1).contains(y), flags & ~Self.allowedFlags == 0,
              (1...3).contains(clicks), (-1200...1200).contains(dx), (-1200...1200).contains(dy) else { return false }
        switch kind {
        case .down, .up: return code <= 1
        case .keyDown, .keyUp:
            // Modifier keys are represented only by the flags of an individual event.
            return code < 127 && !(54...63).contains(code)
        case .move, .scroll: return true
        }
    }

    func point(in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + min(max(0, frame.width - 1), x * frame.width),
                y: frame.minY + min(max(0, frame.height - 1), y * frame.height))
    }
}

nonisolated struct MacAssistRequest: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case invite, poll, frame, end }
    let kind: Kind
    let session: UUID
    let sequence: Int
    var issued = Date()
    var token: UUID?
    var display: UInt32?
    var quality: MacAssistQuality = .balanced
    var controlling = false
    var events: [MacAssistEvent] = []
    var text: String?

    static let maxEvents = 64
    static let maxText = 32 * 1024
    static let maxSize = 128 * 1024

    func valid(at now: Date) -> Bool {
        guard (-10...15).contains(now.timeIntervalSince(issued)), sequence > 0 else { return false }
        if kind != .frame {
            return display == nil && token == nil && !controlling && events.isEmpty && text == nil
        }
        guard token != nil, display != nil, controlling || events.isEmpty,
              events.count <= Self.maxEvents, events.allSatisfy(\.valid) else { return false }
        return text.map { (1...Self.maxText).contains($0.utf8.count) } ?? true
    }
}

nonisolated struct MacAssistReply: Codable, Sendable {
    enum Status: String, Codable, Sendable { case waiting, approved, frame, closed }
    let session: UUID
    let sequence: Int
    let status: Status
    var grant: MacAssistGrant?
    var image: Data?
    var text: String?

    static let maxSize = 3 * 1024 * 1024
    static let maxImage = maxSize - 128 * 1024

    init(_ request: MacAssistRequest, _ status: Status, grant: MacAssistGrant? = nil, image: Data? = nil, text: String? = nil) {
        session = request.session
        sequence = request.sequence
        self.status = status
        self.grant = grant
        self.image = image
        self.text = text
    }

    func matches(_ request: MacAssistRequest) -> Bool {
        guard session == request.session, sequence == request.sequence else { return false }
        switch status {
        case .waiting: return request.kind == .invite || request.kind == .poll
        case .approved: return request.kind == .poll && grant?.valid == true
        case .frame:
            return request.kind == .frame && (1...Self.maxImage).contains(image?.count ?? 0) &&
                (text.map { (1...MacAssistRequest.maxText).contains($0.utf8.count) } ?? true)
        case .closed: return true
        }
    }
}

/// One invitation, one peer, one local decision. Grant and frame history are discarded on stop.
nonisolated struct MacAssistSession {
    let id: UUID
    let peerID: String
    private let began: TimeInterval
    private(set) var lastSeen: TimeInterval
    private(set) var sequence: Int
    private(set) var grant: MacAssistGrant?
    private(set) var lastFrame: UInt32?
    private(set) var capturing = false
    static let approvalTimeout: TimeInterval = 50
    static let idleTimeout: TimeInterval = 8
    static let lifetime: TimeInterval = 30 * 60

    init(_ request: MacAssistRequest, peerID: String, now: Date, uptime: TimeInterval) throws {
        guard request.valid(at: now), request.kind == .invite, request.sequence == 1 else { throw Self.rejected }
        id = request.session
        self.peerID = peerID
        sequence = request.sequence
        began = uptime
        lastSeen = uptime
    }

    func expired(at uptime: TimeInterval) -> Bool {
        uptime - began >= (grant == nil ? Self.approvalTimeout : Self.lifetime) ||
        uptime - lastSeen >= Self.idleTimeout || uptime < lastSeen
    }

    mutating func approve(_ decision: MacAssistGrant, uptime: TimeInterval) throws {
        guard grant == nil, decision.valid, !expired(at: uptime) else { throw Self.rejected }
        grant = decision
    }

    mutating func accept(_ request: MacAssistRequest, peerID: String, now: Date, uptime: TimeInterval) throws {
        guard request.valid(at: now), !expired(at: uptime), peerID == self.peerID, request.session == id,
              request.sequence > sequence, request.kind != .invite, !capturing || request.kind == .end else { throw Self.rejected }
        switch request.kind {
        case .invite: throw Self.rejected
        case .poll: guard lastFrame == nil else { throw Self.rejected }
        case .end: break
        case .frame:
            guard let grant, request.token == grant.token, grant.displays.contains(where: { $0.id == request.display }),
                  !request.controlling || grant.mode == .control,
                  request.events.isEmpty || (request.display == lastFrame && uptime - lastSeen < 2) else { throw Self.rejected }
            capturing = true
        }
        sequence = request.sequence
        lastSeen = uptime
    }

    mutating func finishFrame(_ request: MacAssistRequest, uptime: TimeInterval) throws {
        guard capturing, !expired(at: uptime), request.session == id, request.sequence == sequence,
              request.kind == .frame else { throw Self.rejected }
        lastFrame = request.display
        capturing = false
    }

    static let rejected = MacLinkError("协助请求已过期或未获授权，请重新发起。")
}
