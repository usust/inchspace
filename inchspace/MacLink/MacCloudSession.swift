import CryptoKit
import Foundation

nonisolated struct MacCloudGrant: Codable, Identifiable, Sendable, Equatable {
    let peer: MacPeerKeys
    let peerName: String
    let folder: MacSharedDirectory
    var id: UUID { folder.id }
    var share: MacCloudShare { MacCloudShare(id: id, name: folder.name, writable: folder.writable) }
}

nonisolated struct MacCloudSnapshot: Equatable, Sendable {
    let name: String
    let keys: MacPeerKeys
    let peers: [MacCloudPeer]
    let grants: [MacCloudGrant]
    var syncNotice: String? = nil
    var syncHealth = MacCloudSyncHealth()
    var relay = MacRelayOptions()
    var status = MacRelayStatus()
    var paths: [String: String] = [:]
    var connections: [String: MacCloudConnectionRecord] = [:]
}

/// One identical endpoint on each Mac. All authorization changes, operations and
/// replay journal commits are serialized, regardless of which route delivered a call.
actor MacCloudSession {
    typealias Direct = @Sendable (Data, String) async throws -> Data
    private let identity: MacCloudIdentity
    private let drive: MacCloudDrive
    private let name: String
    private let localHost: String?
    private var lastQuestion = ""
    private let localID: String
    private let channel: MacNearbyChannel?
    private let direct: Direct?
    private let bridge: MacRelayBridge?
#if DEBUG
    private let relayOverride: MacRelayOptions?
#endif
    private var relay = MacRelayOptions()
    private var relayURL: URL { drive.privateRoot.appending(path: localID + ".relay") }
    private var publishedPeers = Set<String>()
    private var publishedRouteOnline: Bool?
    private struct CachedAnnouncement {
        let stamp: MacCloudFileStamp
        let peer: MacCloudPeer
    }
    private var announcementCache = [String: CachedAnnouncement]()
    private var lanFailed = [String: Date]()
    private var paths = [String: String]()
    private var connections = [String: MacCloudConnectionRecord]()
    private var connectionsDirty = false
    private var lastConnectionsSave = Date.distantPast
    private var assistNonces = [UUID: Date]()
    typealias Assist = @Sendable (Data, MacCloudPeer) async throws -> Data
    private let assist: Assist?
    private static let maximumJournalEntries = 2048
    private static let maximumBindings = 512
    private static let stateFileLimit = 16 * 1024 * 1024
    private static let bindingFileLimit = 2 * 1024 * 1024
    private var peers: [MacCloudPeer] = []
    private var grants: [MacCloudGrant] = []
    private var lastPublish = Date.distantPast
    private var active = false
    private var syncHealth = MacCloudSyncHealth()
    private var grantsURL: URL { drive.privateRoot.appending(path: localID + ".grants") }
    private var journalURL: URL { drive.privateRoot.appending(path: localID + ".journal") }
    private var bindingsURL: URL { drive.privateRoot.appending(path: localID + ".operations") }
    private var connectionsURL: URL { drive.privateRoot.appending(path: localID + ".connections") }
    private var peerFile: String { localID + ".inchpeer" }
    nonisolated var cloudRoot: URL { drive.root }

    private struct Receipt: Codable {
        let fingerprint: Data
        let issued: Date
        var identity: Data? = nil
        var result: Data? = nil
        var outcome: MacFileReply? = nil
    }
    private struct OperationProgress {
        let fingerprint: Data
        var committedOffset: Int64
        var updated: Date
    }
    private struct OperationBinding: Codable {
        let fingerprint: Data
        var updated: Date
    }
    private var journal = [String: Receipt]()
    private var progress = [String: OperationProgress]()
    private var bindings = [String: OperationBinding]()
    private var dirtyReceipts = Set<String>()

    init(identity: MacCloudIdentity, drive: MacCloudDrive, name: String, localHost: String? = nil,
         channel: MacNearbyChannel? = nil, direct: Direct? = nil, bridge: MacRelayBridge? = nil,
         relayOverride: MacRelayOptions? = nil,
         assist: Assist? = nil) {
        self.identity = identity
        self.drive = drive
        self.name = MacCloudIdentity.validLabel(name) ? name : "Mac"
        self.localHost = localHost
        localID = identity.keys.id
        self.channel = channel
        self.direct = direct
        self.bridge = bridge
#if DEBUG
        self.relayOverride = relayOverride
#else
        _ = relayOverride
#endif
        self.assist = assist
    }

    static func personal(account: String?) throws -> (MacCloudSession, String) {
        let drive = try MacCloudDrive.personal(expected: account)
        let identity = try MacCloudIdentity.load(account: drive.account)
        let channel = MacNearbyChannel()
        let name = Host.current().localizedName ?? MacLinkLocal.host ?? "Mac"
        return (MacCloudSession(identity: identity, drive: drive, name: name, localHost: MacLinkLocal.host, channel: channel,
                                direct: { try await channel.exchange($0, peerID: $1) }, bridge: MacRelayBridge(),
                                assist: { try await MacAssistController.shared.receive($0, from: $1) }), drive.account)
    }

    func start() throws -> MacCloudSnapshot {
        try drive.prepare()
        do {
            if FileManager.default.fileExists(atPath: grantsURL.path) {
                grants = try PropertyListDecoder().decode([MacCloudGrant].self, from: Data(contentsOf: grantsURL))
            }
            if let stored = try state([String: Receipt].self, at: journalURL, limit: Self.stateFileLimit) {
                journal = stored
            }
            if let stored = try state([String: OperationBinding].self, at: bindingsURL,
                                      limit: Self.bindingFileLimit) {
                bindings = stored
            }
#if DEBUG
            if let relayOverride {
                relay = relayOverride
            } else if FileManager.default.fileExists(atPath: relayURL.path) {
                let packet = try MacCloudPacket.decode(Data(contentsOf: relayURL))
                relay = try identity.open(MacRelayOptions.self, packet: packet, kind: .settings, from: identity.keys, id: packet.id)
                _ = try relay.endpoint?.validated()
            }
#else
            if FileManager.default.fileExists(atPath: relayURL.path) {
                let packet = try MacCloudPacket.decode(Data(contentsOf: relayURL))
                relay = try identity.open(MacRelayOptions.self, packet: packet, kind: .settings, from: identity.keys, id: packet.id)
                _ = try relay.endpoint?.validated()
            }
#endif
        } catch { throw MacLinkError("无法读取本机授权、操作记录或中继配置，互联已暂停。") }
        if let bytes = try? boundedFile(connectionsURL, limit: Self.bindingFileLimit),
           let packet = try? MacCloudPacket.decode(bytes),
           let values = try? identity.open([String: MacCloudConnectionRecord].self, packet: packet,
                                           kind: .diagnostics, from: identity.keys, id: packet.id) {
            connections = Dictionary(uniqueKeysWithValues: Array(values.mapValues { $0.sanitized() }.sorted {
                ($0.value.lastAttempt ?? .distantPast) > ($1.value.lastAttempt ?? .distantPast)
            }.prefix(64)))
            paths = connections.compactMapValues { $0.lastSuccess == nil ? nil : $0.path }
        }
        let loadedAt = Date()
        let pruned = pruneOperationState(at: loadedAt)
        if pruned {
            try persistReceipts()
            try persistBindings()
        }
        try Task.checkCancellation()
        active = true
        do {
            let initial = try poll(force: true)
            channel?.start(id: localID) { [weak self] data in await self?.respondLive(data, via: nil) }
            return initial
        } catch {
            stop(withdraw: false)
            throw error
        }
    }

    func stop(withdraw: Bool) {
        flushConnections()
        active = false
        channel?.stop()
        bridge?.stop()
        if withdraw { drive.remove(peerFile) }
    }

    var snapshot: MacCloudSnapshot {
        .init(name: name, keys: identity.keys, peers: peers, grants: grants, syncNotice: drive.syncNotice(for: peerFile),
              syncHealth: syncHealth, relay: relay, status: bridge?.status ?? MacRelayStatus(),
              paths: paths, connections: connections)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard active else { throw MacLinkError("我的 Mac 已暂停。") }
        try drive.check()
    }

    func share(_ url: URL, writable: Bool, with peer: MacCloudPeer) throws -> MacCloudSnapshot {
        try check()
        guard peers.contains(where: { $0.keys == peer.keys }), peer.id != localID else {
            throw MacLinkError("对方设备已变化，请刷新后重新选择。")
        }
        let folder = try MacSharedDirectory(url: url, writable: writable)
        guard !grants.contains(where: { $0.peer == peer.keys && $0.folder.name == folder.name }) else {
            throw MacLinkError("已向这台 Mac 共享过同名文件夹。要更改权限，请先停止原共享。")
        }
        guard grants.count < 64 else { throw MacLinkError("本机最多可保存 64 项文件夹授权。") }
        let grant = MacCloudGrant(peer: peer.keys, peerName: peer.name, folder: folder)
        try save(grants + [grant])
        return snapshot
    }

    func revoke(_ id: UUID) throws -> MacCloudSnapshot {
        // Local revocation must also work while Drive is disconnected.
        try save(grants.filter { $0.id != id })
        return snapshot
    }

    private func save(_ updated: [MacCloudGrant]) throws {
        try PrivateFile.writeAtomically(try PropertyListEncoder().encode(updated), to: grantsURL)
        grants = updated
        lastPublish = .distantPast
        // Availability of the cloud never determines the local permission boundary.
        if active { try? publish(at: Date()) }
    }

    private func publish(at now: Date) throws {
        let groups = Dictionary(grouping: grants, by: { $0.peer.id })
        let permissions = groups.values.compactMap { group -> (MacPeerKeys, [MacCloudShare])? in
            guard let target = group.first?.peer else { return nil }
            return (target, group.map(\.share))
        }
        let routes = peers.map { ($0.keys, routeAdvertisement(for: $0.id)) }
        let announcement = try identity.announce(name: name, at: now, grants: permissions, localHost: localHost,
                                                tickets: relay.tickets(for: peers), routes: routes)
        try drive.publish(announcement, as: peerFile)
        publishedPeers = Set(peers.map(\.id))
        publishedRouteOnline = bridge?.status.online ?? false
        lastPublish = now
        syncHealth.lastPublished = now
        let upload = drive.uploadStatus(for: peerFile, at: now)
        syncHealth.announcement = upload.state
        syncHealth.announcementError = upload.message
    }

    private func routeAdvertisement(for peerID: String) -> MacRouteAdvertisement {
        var transports = Set<MacRouteTransport>()
        if relay.mode != .relay { transports.insert(.local) }
        if relay.mode != .local, relay.endpoint != nil { transports.insert(.relay) }
        if relay.mode == .automatic { transports.insert(.cloud) }
        return MacRouteAdvertisement(version: MacRouteAdvertisement.currentVersion, transports: transports,
                                     mode: relay.mode, relayConfigured: relay.endpoint != nil,
                                     relayOnline: bridge?.status.online ?? false, operationQuery: true,
                                     blocked: relay.blocked.contains(peerID) || relay.revoked.contains(peerID))
    }

    func poll(force: Bool = false) throws -> MacCloudSnapshot {
        try check()
        let now = Date()
        let files = try drive.names()
        let present = Set(files)
        announcementCache = announcementCache.filter { present.contains($0.key + ".inchpeer") }
        let temporaryCleanup = drive.cleanTemporaryFiles(olderThan: 600, at: now)
        let transportCleanup = drive.cleanExpiredTransportFiles(localID: localID, at: now, olderThan: 600)
        _ = temporaryCleanup
        _ = transportCleanup
        var discovered = [String: MacCloudPeer]()
        for file in files where file.hasSuffix(".inchpeer") && file != peerFile {
            let id = String(file.dropLast(".inchpeer".count))
            guard MacNearbyChannel.serviceName(id) != nil, discovered.count < 64 else { continue }
            if let cached = announcementCache[id], cached.stamp == drive.fileStamp(file, limit: 256 * 1024),
               cached.peer.seen >= now.addingTimeInterval(-30 * 86400) {
                discovered[id] = cached.peer
                continue
            }
            guard let snapshot = try? drive.readSnapshot(file, limit: 256 * 1024) else {
                announcementCache[id] = nil
                continue
            }
            if identity.isExpiredPeerAnnouncement(snapshot.data, expectedID: id, now: now) {
                if drive.removeExpiredAnnouncement(file, verified: snapshot.stamp, at: now) {
                    announcementCache[id] = nil
                }
                continue
            }
            guard let peer = try? identity.peer(snapshot.data, expectedID: id, now: now) else {
                announcementCache[id] = nil
                continue
            }
            announcementCache[id] = CachedAnnouncement(stamp: snapshot.stamp, peer: peer)
            discovered[id] = peer
        }
        peers = discovered.values.sorted {
            if $0.name == $1.name { return $0.id < $1.id }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        var options = relay
        if try options.update(from: peers, now: now) { try storeRelay(options) }
        var cycleFailed = false
        do { try updateBridge() }
        catch {
            cycleFailed = true
            let message = (error as? MacLinkError)?.diagnosticReason ?? "无法更新私有中继配置。"
            syncHealth.lastError = message
            syncHealth.lastErrorAt = now
        }
        let routeOnline = bridge?.status.online ?? false
        if force || now.timeIntervalSince(lastPublish) >= 90 ||
            publishedPeers != Set(discovered.keys) || publishedRouteOnline != routeOnline {
            do { try publish(at: now) }
            catch let error as MacLinkError where error.kind == .driveUnavailable || error.kind == .accountChanged {
                throw error
            } catch {
                cycleFailed = true
                let message = (error as? MacLinkError)?.diagnosticReason ??
                    "无法更新本机设备信息，请检查云盘可用空间。"
                syncHealth.announcement = .failed
                syncHealth.announcementError = message
                syncHealth.lastError = message
                syncHealth.lastErrorAt = now
            }
        } else {
            let upload = drive.uploadStatus(for: peerFile, at: now)
            syncHealth.announcement = upload.state
            syncHealth.announcementError = upload.message
            if let published = upload.lastPublished { syncHealth.lastPublished = published }
        }
        var pending = [(String, UUID, String)]()
        for file in files where file.hasPrefix(localID + "_") {
            let parts = file.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, ["inchreq", "inchqry"].contains(parts[1]),
                  let id = UUID(uuidString: String(parts[0].dropFirst(localID.count + 1))),
                  parts[0] == localID + "_" + id.uuidString else { continue }
            if drive.expired(file, at: now) { drive.remove(file); continue }
            if relay.mode == .automatic { pending.append((file, id, String(parts[1]))) }
        }
        syncHealth.pendingRequests = pending.count
        // Rotate through incoming files. An evicted iCloud placeholder must not starve new requests.
        pending.sort { $0.0 < $1.0 }
        let start = pending.firstIndex { $0.0 > lastQuestion } ?? 0
        for offset in 0..<min(pending.count, 8) {
            let (file, id, suffix) = pending[(start + offset) % pending.count]
            lastQuestion = file
            guard let data = try drive.read(file, limit: MacCloudPacket.maxSize) else { continue }
            guard let packet = try? MacCloudPacket.decode(data), packet.id == id,
                  let response = respond(to: data, decoded: packet, viaCloud: true) else { continue }
            let replySuffix = suffix == "inchqry" ? "inchsts" : "inchres"
            do {
                try drive.publish(response, as: packet.from + "_" + id.uuidString + "." + replySuffix)
                drive.remove(file)
            } catch let error as MacLinkError where error.kind == .driveUnavailable || error.kind == .accountChanged {
                throw error
            } catch {
                cycleFailed = true
                let message = (error as? MacLinkError)?.diagnosticReason ??
                    "无法写入请求回复，请检查云盘可用空间。"
                syncHealth.lastError = message
                syncHealth.lastErrorAt = now
            }
        }
        if lastPublish != .distantPast { syncHealth.lastPublished = lastPublish }
        if syncHealth.announcement == .waiting, lastPublish != .distantPast {
            let upload = drive.uploadStatus(for: peerFile, at: now)
            syncHealth.announcement = upload.state
            syncHealth.announcementError = upload.message
        }
        if cycleFailed {
            syncHealth.consecutiveFailures = min(syncHealth.consecutiveFailures + 1, 5)
        } else {
            syncHealth.lastSuccess = now
            syncHealth.consecutiveFailures = 0
        }
        return snapshot
    }

    /// Called by the LAN listener and cloud inbox. Only authenticated requests for
    /// locally granted IDs reach the file service. The peer's own advertised grants
    /// are never used here as authority over this Mac.
    func respond(to data: Data, decoded: MacCloudPacket? = nil, viaCloud: Bool = false) -> Data? {
        guard (try? check()) != nil, let packet = decoded ?? (try? MacCloudPacket.decode(data)),
              let source = grants.first(where: { $0.peer.id == packet.from })?.peer ?? peers.first(where: { $0.id == packet.from })?.keys else {
            return nil
        }
        let now = Date()
        if packet.purpose == .operationQuery {
            guard relay.mode == .automatic || !viaCloud,
                  let query = try? identity.open(MacOperationQuery.self, packet: packet,
                                                 kind: .operationQuery, from: source, id: packet.id),
                  query.isCurrent(at: now) else { return nil }
            let status = operationStatus(for: query, from: source, operationID: packet.id, at: now)
            return try? identity.seal(status, kind: .operationStatus, to: source, id: packet.id)
        }
        guard packet.purpose == nil || packet.purpose == .call,
              let call = try? identity.open(MacCloudCall.self, packet: packet, kind: .call, from: source, id: packet.id),
              call.isCurrent(at: now), !viaCloud || (relay.mode == .automatic && call.request.chunk == nil) else { return nil }
        func reply(_ result: MacFileReply) -> Data? {
            try? self.identity.seal(result, kind: .reply, to: source, id: packet.id)
        }
        let request = call.request
        guard let grant = grants.first(where: { $0.peer == source && $0.id == request.shareID }) else {
            return reply(MacFileReply(error: "对方未授权或已停止共享这个文件夹。"))
        }
        let key = packet.from + packet.id.uuidString
        pruneOperationState(at: now)
        if let part = request.chunk, (try? part.size()) == nil { return reply(MacFileReply(error: "分块参数无效。")) }
        let requestIdentity = operationIdentity(request)
        if request.chunk != nil {
            switch bindOperation(key, fingerprint: requestIdentity, at: now) {
            case .accepted: break
            case .conflict:
                return reply(MacFileReply(error: "操作标识与原请求不一致。"))
            case .unavailable:
                return reply(MacFileReply(error: "对方无法保存操作状态，本次操作已取消。"))
            }
            if let existing = progress[key], existing.fingerprint != requestIdentity {
                return reply(MacFileReply(error: "操作标识与原请求不一致。"))
            }
        }
        // Intermediate writes are verified from the staged file itself. A final
        // publication and other mutations get one durable receipt per operation.
        let finalChunk = request.chunk.map { part in
            request.data != nil && part.offset + Int64(request.data?.count ?? 0) == part.total
        } ?? false
        let commits = request.mutating && (request.chunk == nil || finalChunk)
        let fingerprint = requestFingerprint(request)
        if let existing = journal[key] {
            guard existing.identity == nil || existing.identity == requestIdentity else {
                return reply(MacFileReply(error: "操作标识与原请求不一致。"))
            }
            if existing.identity == nil, request.chunk != nil, existing.fingerprint != fingerprint {
                return reply(MacFileReply(error: "操作标识与原请求不一致。"))
            }
            if let outcome = resolvedReply(existing, source: source, operationID: packet.id) {
                if dirtyReceipts.contains(key) {
                    _ = retryPersistReceipt(key, request: request, grant: grant, outcome: outcome, at: now)
                } else {
                    cleanupPublication(request, outcome: outcome, in: grant)
                }
                return existing.result ?? reply(outcome)
            }
            if commits, existing.fingerprint == fingerprint, let result = existing.result {
                return result
            }
            if commits, request.chunk != nil, finalChunk, existing.fingerprint == fingerprint {
                // A pending final chunk can be safely resumed from its staged file.
            } else if !commits, let chunk = request.chunk {
                if recoveryState(for: request, in: grant) == .published {
                    let outcome = MacFileReply(received: chunk.total)
                    let response = reply(outcome)
                    _ = completeReceipt(key, response: response, outcome: outcome,
                                        request: request, grant: grant, at: now)
                    return response
                }
                return reply(MacFileReply(error: "操作结果尚未确认，请稍后查询。"))
            } else if commits, existing.fingerprint == fingerprint {
                return reply(MacFileReply(error: "上次操作的结果无法确认，请先刷新目录。"))
            } else {
                return reply(MacFileReply(error: "操作标识与原请求不一致。"))
            }
        } else if commits {
            guard journal.count < 2048 else { return reply(MacFileReply(error: "文件操作过于频繁，请稍后再试。")) }
            journal[key] = Receipt(fingerprint: fingerprint, issued: call.issued, identity: requestIdentity)
            do { try persistReceipts() }
            catch {
                journal[key] = nil
                return reply(MacFileReply(error: "对方无法保存操作记录，本次修改已取消。"))
            }
        }
        let result: MacFileReply
        do { result = try grant.folder.perform(request) }
        catch { result = MacFileReply(error: (error as? MacLinkError)?.message ?? "对方无法完成文件操作，请检查权限。") }
        let response = reply(result)
        if request.chunk != nil, !commits, let received = result.received {
            progress[key] = OperationProgress(fingerprint: requestIdentity,
                                              committedOffset: max(existingProgress(key)?.committedOffset ?? 0, received),
                                              updated: now)
        }
        if commits {
            _ = completeReceipt(key, response: response, outcome: result,
                                request: request, grant: grant, at: now)
        }
        return response
    }

    private func existingProgress(_ key: String) -> OperationProgress? { progress[key] }

    private func resolvedReply(_ receipt: Receipt, source: MacPeerKeys, operationID: UUID) -> MacFileReply? {
        if let outcome = receipt.outcome { return outcome }
        guard let result = receipt.result, let packet = try? MacCloudPacket.decode(result) else { return nil }
        return try? identity.open(MacFileReply.self, packet: packet, kind: .reply, from: source, id: operationID)
    }

    private func recoveryState(for request: MacFileRequest,
                               in grant: MacCloudGrant) -> MacChunkRecoveryState? {
        guard request.action == .upload, let name = request.name, let chunk = request.chunk else { return nil }
        return try? grant.folder.chunkRecoveryState(chunk, path: request.path, name: name)
    }

    private func cleanupPublication(_ request: MacFileRequest, outcome: MacFileReply,
                                    in grant: MacCloudGrant) {
        guard outcome.error == nil, request.action == .upload, let name = request.name,
              let chunk = request.chunk, outcome.received == chunk.total else { return }
        _ = grant.folder.finishChunkPublication(chunk, path: request.path, name: name)
    }

    @discardableResult
    private func completeReceipt(_ key: String, response: Data?, outcome: MacFileReply,
                                 request: MacFileRequest, grant: MacCloudGrant, at now: Date) -> Bool {
        journal[key]?.result = response
        journal[key]?.outcome = outcome
        progress[key] = nil
        do {
            try persistReceipts()
            dirtyReceipts.remove(key)
            cleanupPublication(request, outcome: outcome, in: grant)
            return true
        } catch {
            dirtyReceipts.insert(key)
            syncHealth.lastError = "无法保存操作结果，请稍后刷新核对。"
            syncHealth.lastErrorAt = now
            return false
        }
    }

    @discardableResult
    private func retryPersistReceipt(_ key: String, request: MacFileRequest, grant: MacCloudGrant,
                                     outcome: MacFileReply, at now: Date) -> Bool {
        _ = outcome
        do {
            try persistReceipts()
            dirtyReceipts.remove(key)
            cleanupPublication(request, outcome: journal[key]?.outcome ?? outcome, in: grant)
            return true
        } catch {
            syncHealth.lastError = "无法保存操作结果，请稍后刷新核对。"
            syncHealth.lastErrorAt = now
            return false
        }
    }

    private enum BindingResult {
        case accepted, conflict, unavailable
    }

    private func bindOperation(_ key: String, fingerprint: Data, at now: Date) -> BindingResult {
        if let existing = bindings[key] {
            guard existing.fingerprint == fingerprint else { return .conflict }
            if now.timeIntervalSince(existing.updated) >= 300 {
                bindings[key]?.updated = now
                try? persistBindings()
            }
            return .accepted
        }
        if let receipt = journal[key], let stored = receipt.identity, stored != fingerprint {
            return .conflict
        }
        guard bindings.count < Self.maximumBindings else { return .unavailable }
        bindings[key] = OperationBinding(fingerprint: fingerprint, updated: now)
        do {
            try persistBindings()
        } catch {
            bindings[key] = nil
            return .unavailable
        }
        return .accepted
    }

    private func operationStatus(for query: MacOperationQuery, from source: MacPeerKeys,
                                 operationID: UUID, at now: Date) -> MacOperationStatus {
        let request = query.request
        pruneOperationState(at: now)
        let key = source.id + operationID.uuidString
        let requestIdentity = operationIdentity(request)
        if let binding = bindings[key], binding.fingerprint != requestIdentity {
            return .init(state: .failed, reply: MacFileReply(error: "操作标识与原请求不一致。"))
        }
        let grant = grants.first(where: { $0.peer == source && $0.id == request.shareID })
        if let receipt = journal[key] {
            if let stored = receipt.identity, stored != requestIdentity {
                return .init(state: .failed, reply: MacFileReply(error: "操作标识与原请求不一致。"))
            }
            if receipt.identity == nil, request.chunk != nil {
                return .init(state: .unknown)
            }
            if let outcome = resolvedReply(receipt, source: source, operationID: operationID) {
                if dirtyReceipts.contains(key), let grant {
                    _ = retryPersistReceipt(key, request: request, grant: grant, outcome: outcome, at: now)
                } else if let grant {
                    cleanupPublication(request, outcome: outcome, in: grant)
                }
                return .init(state: outcome.error == nil ? .executed : .failed,
                             received: outcome.received, reply: outcome)
            }
            guard let grant else { return .init(state: .unknown) }
            if let chunk = request.chunk, request.action == .upload, let state = recoveryState(for: request, in: grant) {
                switch state {
                case .published:
                    let outcome = MacFileReply(received: chunk.total)
                    let response = try? identity.seal(outcome, kind: .reply, to: source, id: operationID)
                    journal[key]?.result = response
                    journal[key]?.outcome = outcome
                    progress[key] = nil
                    do {
                        try persistReceipts()
                        dirtyReceipts.remove(key)
                        cleanupPublication(request, outcome: outcome, in: grant)
                    } catch {
                        dirtyReceipts.insert(key)
                        syncHealth.lastError = "无法保存操作结果，请稍后刷新核对。"
                        syncHealth.lastErrorAt = now
                    }
                    return .init(state: .executed, received: chunk.total, reply: outcome)
                case .staged(let offset):
                    return .init(state: .inProgress, received: offset)
                case .ready:
                    return .init(state: .notExecuted)
                case .absent:
                    if let original = query.originalIssued, now.timeIntervalSince(original) > 1860 {
                        return .init(state: .unknown)
                    }
                    return .init(state: .notExecuted)
                case .conflict:
                    return .init(state: .unknown)
                }
            }
            return .init(state: .unknown)
        }
        guard let grant else {
            return .init(state: .failed, reply: MacFileReply(error: "对方未授权或已停止共享这个文件夹。"))
        }
        if request.action == .upload, let chunk = request.chunk {
            if let state = recoveryState(for: request, in: grant) {
                switch state {
                case .published:
                    return .init(state: .executed, received: chunk.total,
                                 reply: MacFileReply(received: chunk.total))
                case .staged(let offset):
                    return .init(state: .inProgress, received: offset)
                case .ready:
                    return .init(state: .notExecuted)
                case .absent:
                    if let original = query.originalIssued, now.timeIntervalSince(original) > 1860 {
                        return .init(state: .unknown)
                    }
                    return .init(state: .notExecuted)
                case .conflict:
                    return .init(state: .unknown)
                }
            }
        }
        if let ongoing = progress[key] {
            guard ongoing.fingerprint == requestIdentity else {
                return .init(state: .failed, reply: MacFileReply(error: "操作标识与原请求不一致。"))
            }
            return .init(state: .inProgress, received: ongoing.committedOffset)
        }
        if request.chunk != nil, request.action == .download {
            return readOnlyStatus(grant.folder, request: request)
        }
        if !request.mutating {
            return readOnlyStatus(grant.folder, request: request)
        }
        if let original = query.originalIssued, now.timeIntervalSince(original) > 1860 {
            return .init(state: .unknown)
        }
        return .init(state: .notExecuted)
    }

    private func readOnlyStatus(_ folder: MacSharedDirectory, request: MacFileRequest) -> MacOperationStatus {
        do {
            let reply = try folder.perform(request)
            return .init(state: reply.error == nil ? .executed : .failed, received: reply.received, reply: reply)
        } catch {
            let reply = MacFileReply(error: (error as? MacLinkError)?.message ?? "无法核对只读操作。")
            return .init(state: .failed, reply: reply)
        }
    }

    private func operationIdentity(_ request: MacFileRequest) -> Data {
        var value = request
        value.data = nil
        value.checksum = nil
        value.operationID = nil
        if let chunk = value.chunk {
            value.chunk = MacFileChunk(offset: 0, total: chunk.total, digest: chunk.digest)
        }
        return requestFingerprint(value)
    }

    private func requestFingerprint(_ request: MacFileRequest) -> Data {
        var value = request
        value.operationID = nil
        return Data(SHA256.hash(data: (try? PropertyListEncoder().encode(value)) ?? Data()))
    }

    @discardableResult
    private func pruneOperationState(at now: Date) -> Bool {
        let journalCount = journal.count
        let bindingCount = bindings.count
        journal = journal.filter { now.timeIntervalSince($0.value.issued) < 1800 }
        if journal.count >= Self.maximumJournalEntries {
            journal = Dictionary(uniqueKeysWithValues: journal.sorted {
                $0.value.issued > $1.value.issued
            }.prefix(Self.maximumJournalEntries * 7 / 8).map { ($0.key, $0.value) })
        }
        progress = progress.filter { now.timeIntervalSince($0.value.updated) < 1800 }
        if progress.count >= 512 {
            let keep = progress.sorted { $0.value.updated > $1.value.updated }.prefix(384)
            progress = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        bindings = bindings.filter { now.timeIntervalSince($0.value.updated) < 86400 }
        if bindings.count >= Self.maximumBindings {
            let keep = bindings.sorted { $0.value.updated > $1.value.updated }.prefix(Self.maximumBindings * 3 / 4)
            bindings = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        dirtyReceipts.formIntersection(journal.keys)
        return journal.count != journalCount || bindings.count != bindingCount
    }

    private func persistReceipts() throws {
        try PrivateFile.writeAtomically(try PropertyListEncoder().encode(journal), to: journalURL)
    }

    private func persistBindings() throws {
        try PrivateFile.writeAtomically(try PropertyListEncoder().encode(bindings), to: bindingsURL)
    }

    private nonisolated func boundedFile(_ url: URL, limit: Int) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size >= 0, size <= limit else {
            throw MacLinkError("本机操作记录超过限制。")
        }
        return try Data(contentsOf: url)
    }

    private nonisolated func state<T: Decodable>(_ type: T.Type, at url: URL, limit: Int) throws -> T? {
        guard let data = try boundedFile(url, limit: limit) else { return nil }
        return try PropertyListDecoder().decode(type, from: data)
    }

    func send(_ request: MacFileRequest, to peer: MacCloudPeer, timeout: Duration = .seconds(90)) async throws -> MacFileReply {
        do {
            return try await sendRequest(request, to: peer, timeout: timeout)
        } catch let error as MacLinkError {
            if !Task.isCancelled { recordFailure(peer: peer.id, error: error) }
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let mapped = MacLinkError("实时连接中断。请检查两台 Mac 的连接方式，或查看设备诊断后重试。",
                                      code: .routeUnavailable)
            recordFailure(peer: peer.id, error: mapped)
            throw mapped
        }
    }

    private func sendRequest(_ request: MacFileRequest, to peer: MacCloudPeer,
                             timeout: Duration) async throws -> MacFileReply {
        try check()
        guard let target = peers.first(where: { $0.keys == peer.keys }),
              let share = target.shares.first(where: { $0.id == request.shareID }), !request.mutating || share.writable else {
            throw MacLinkError("此 Mac 或文件夹的共享权限已变化，请返回设备列表确认。")
        }
        if request.chunk != nil, !target.supportsLive {
            throw MacLinkError("请先在另一台 Mac 更新寸空间，再传输大文件。", code: .peerUnsupported)
        }
        guard (request.data?.count ?? 0) <= MacFileRequest.maxBytes else { throw MacLinkError("单个文件不能超过 32 MiB。") }
        let seconds = routeSeconds(timeout)
        guard seconds.isFinite, seconds > 0 else {
            throw MacLinkError("连接时间过长，请检查对方是否在线。", code: .timeout)
        }
        let operationID = request.operationID ?? UUID()
        var sealedRequest = request
        sealedRequest.operationID = operationID
        let callIssued = Date()
        let start = ContinuousClock.now
        let totalDeadline = start.advanced(by: .seconds(seconds))
        let data = try identity.seal(MacCloudCall(issued: callIssued, request: sealedRequest), kind: .call,
                                     to: peer.keys, id: operationID)
        let plan = routePlan(to: target, request: sealedRequest)
        recordAttempt(peer: target.id, at: callIssued)
        func openReply(_ data: Data) throws -> MacFileReply {
            try identity.open(MacFileReply.self, packet: MacCloudPacket.decode(data), kind: .reply,
                              from: peer.keys, id: operationID)
        }
        let replyIdentity = identity
        let replyKeys = peer.keys
        let canOpenReply: @Sendable (Data) -> Bool = { bytes in
            guard let packet = try? MacCloudPacket.decode(bytes) else { return false }
            return (try? replyIdentity.open(MacFileReply.self, packet: packet, kind: .reply,
                                            from: replyKeys, id: operationID)) != nil
        }

        let querySupported = target.supportsOperationQuery
        let reserve = querySupported ? min(8.0, seconds * 0.15) : 0
        let workSeconds = max(0, seconds - reserve)
        let workDeadline = start.advanced(by: .seconds(workSeconds))
        let liveSeconds = plan.cloud ? min(workSeconds, min(30, seconds * 0.45)) : workSeconds
        var attemptedDelivery = false
        var liveTimedOut = false
        if plan.local || plan.relay, liveSeconds > 0 {
            attemptedDelivery = true
            let outcome = await attemptLive(data, peer: target, plan: plan,
                                            localSeconds: plan.cloud ? min(liveSeconds, min(12, seconds * 0.3)) : liveSeconds,
                                            relaySeconds: liveSeconds, accepts: canOpenReply)
            liveTimedOut = outcome.timedOut
            if let bytes = outcome.data, let response = try? openReply(bytes) {
                try check()
                recordSuccess(peer: target.id, path: outcome.path ?? "实时连接")
                return response
            }
            if outcome.cancelled || Task.isCancelled { throw CancellationError() }
        }
        try check()
        var lastError: MacLinkError
        if plan.cloud, ContinuousClock.now < workDeadline {
            attemptedDelivery = true
            if Date().timeIntervalSince(target.seen) > 210 {
                throw MacLinkError("对方设备已离线或云盘同步长时间未更新。请确认对方 Mac 已唤醒并运行寸空间。",
                                   code: .peerOffline)
            }
            let response = try await cloudAttempt(data, operationID: operationID, peer: target,
                                                  deadline: workDeadline)
            if let response {
                recordSuccess(peer: target.id, path: "iCloud 云盘")
                return response
            }
            if syncHealth.announcement == .failed || syncHealth.announcement == .unknown ||
                syncHealth.announcementError != nil {
                lastError = MacLinkError("iCloud 同步尚未完成，暂时无法确认对方是否收到请求。请稍后重试。",
                                         code: .syncIncomplete)
            } else {
                lastError = MacLinkError("暂未收到对方回复。请确认另一台 Mac 已唤醒、寸空间正在运行，且两台设备的 iCloud 云盘同步正常。",
                                         code: .timeout)
            }
        } else {
            lastError = liveTimedOut
                ? MacLinkError("实时连接超时。请确认两台 Mac 已唤醒，并检查局域网或私有中继连接。",
                               code: .timeout)
                : routeFailure(plan: plan, target: target, request: sealedRequest)
        }
        if attemptedDelivery, querySupported, ContinuousClock.now < totalDeadline {
            if let reconciled = try await reconcile(operationID: operationID, peer: target,
                                                    request: sealedRequest, callIssued: callIssued,
                                                    plan: plan, deadline: totalDeadline) {
                if let reply = reconciled.status.reply, reconciled.status.state != .notExecuted {
                    recordSuccess(peer: target.id, path: reconciled.path)
                    return reply
                }
                if reconciled.status.state == .inProgress, let received = reconciled.status.received {
                    recordSuccess(peer: target.id, path: reconciled.path)
                    return MacFileReply(received: received)
                }
                if reconciled.status.state == .notExecuted {
                    throw MacLinkError("对方尚未收到本次操作，可以安全重试。", code: .operationNotExecuted)
                }
            }
            if request.mutating || plan.cloud {
                throw MacLinkError("未能确认操作是否已执行。请先刷新目录核对结果，再决定是否重试。",
                                   code: .operationUnknown)
            }
        }
        throw lastError
    }

    private func cloudAttempt(_ data: Data, operationID: UUID, peer: MacCloudPeer,
                              deadline: ContinuousClock.Instant) async throws -> MacFileReply? {
        let question = peer.id + "_" + operationID.uuidString + ".inchreq"
        let answer = localID + "_" + operationID.uuidString + ".inchres"
        guard ContinuousClock.now < deadline else { return nil }
        recordAttempt(peer: peer.id, at: Date())
        do { try drive.publish(data, as: question) }
        catch let error as MacLinkError where error.kind == .driveUnavailable || error.kind == .accountChanged {
            throw error
        } catch {
            throw MacLinkError("无法写入 iCloud 云盘请求，请检查同步和可用空间。", code: .syncIncomplete)
        }
        defer { drive.remove(question); drive.remove(answer) }
        while ContinuousClock.now < deadline {
            try check()
            guard relay.mode == .automatic else { throw CancellationError() }
            if drive.uploadStatus(for: question, at: Date()).state == .failed {
                throw MacLinkError("请求尚未上传到 iCloud 云盘，请检查网络和云盘可用空间。",
                                   code: .syncIncomplete)
            }
            if let bytes = try drive.read(answer, limit: MacCloudPacket.maxSize),
               let packet = try? MacCloudPacket.decode(bytes),
               packet.id == operationID, packet.from == peer.id,
               let response = try? identity.open(MacFileReply.self, packet: packet, kind: .reply,
                                                 from: peer.keys, id: operationID) {
                return response
            }
            let remaining = routeSeconds(ContinuousClock.now.duration(to: deadline))
            guard remaining > 0 else { break }
            try await Task.sleep(for: .seconds(min(0.5, remaining)))
        }
        return nil
    }

    private func routePlan(to target: MacCloudPeer, request: MacFileRequest) -> MacRoutePlan {
        let advertised = target.route?.isSupported == true ? target.route : nil
        let bridgeReady = bridge?.status.online == true && bridge?.status.peers.contains(target.id) == true
        let localBlocked = relay.blocked.contains(target.id) || relay.revoked.contains(target.id)
        let peerBlocked = advertised?.blocked == true
        var plan = MacRoutePlan()
        plan.local = direct != nil && relay.mode != .relay &&
            (advertised == nil || advertised?.transports.contains(.local) == true)
        let peerAllowsRelay = advertised.map { route in
            route.mode != .local && route.relayConfigured && route.transports.contains(.relay)
        } ?? target.supportsLive
        plan.relay = relay.mode != .local && bridge != nil && bridgeReady &&
            peerAllowsRelay && !localBlocked && !peerBlocked
        let localSyncReady = syncHealth.announcement != .failed && syncHealth.announcement != .unknown &&
            syncHealth.announcementError == nil
        plan.cloud = request.chunk == nil && relay.mode == .automatic && localSyncReady &&
            (advertised == nil || (advertised?.mode == .automatic && advertised?.transports.contains(.cloud) == true))
        plan.localBlocked = localBlocked
        plan.peerBlocked = peerBlocked
        return plan
    }

    private func attemptLive(_ data: Data, peer: MacCloudPeer, plan: MacRoutePlan,
                             localSeconds: Double, relaySeconds: Double,
                             accepts: @escaping @Sendable (Data) -> Bool) async -> MacRouteOutcome {
        let direct = self.direct
        let bridge = self.bridge
        return await withTaskGroup(of: MacRouteOutcome.self) { group in
            if plan.local, let direct, localSeconds > 0 {
                group.addTask {
                    await directAttempt(direct, data: data, peer: peer.id, timeout: localSeconds,
                                        accepts: accepts)
                }
            }
            if plan.relay, let bridge, relaySeconds > 0 {
                group.addTask {
                    await relayAttempt(bridge, data: data, peer: peer.id, timeout: relaySeconds,
                                       accepts: accepts)
                }
            }
            var sawTimeout = false
            var allCancelled = true
            var received = false
            while let outcome = await group.next() {
                received = true
                if outcome.data != nil {
                    group.cancelAll()
                    return outcome
                }
                sawTimeout = sawTimeout || outcome.timedOut
                allCancelled = allCancelled && outcome.cancelled
            }
            guard received else { return .failed }
            if sawTimeout { return .timeout() }
            if allCancelled { return .cancellation() }
            return .failed
        }
    }

    private func routeFailure(plan: MacRoutePlan, target: MacCloudPeer,
                              request: MacFileRequest) -> MacLinkError {
        let advertised = target.route?.isSupported == true ? target.route : nil
        if plan.peerBlocked {
            return MacLinkError("对方限制了本机的私有中继连接。请改用同一局域网或自动选择，或在对方解除限制后重试。",
                                code: .blockedByPeer)
        }
        if (relay.mode == .local && advertised?.mode == .relay) ||
            (relay.mode == .relay && advertised?.mode == .local) {
            return MacLinkError("本机与对方的连接模式限制不兼容。请让其中一端改为自动选择。",
                                code: .routeConflict)
        }
        if relay.mode == .relay {
            return MacLinkError("本机实时连接已强制使用私有中继，但当前未能建立中继连接。请确认对方已接入并在线。",
                                code: .forcedRelay)
        }
        if relay.mode == .local {
            return MacLinkError("本机实时连接仅允许局域网，当前未能建立局域网连接。",
                                code: .localOnly)
        }
        if advertised?.mode == .local {
            return MacLinkError("对方将实时连接限制为仅局域网，当前未能局域网直连。请连接同一局域网，或请对方调整连接模式。",
                                code: .peerLocalOnly)
        }
        if advertised?.mode == .relay {
            return MacLinkError("对方强制实时连接使用私有中继，当前中继不可用。请让两台 Mac 接入同一中继。",
                                code: .forcedRelay)
        }
        if plan.localBlocked {
            return MacLinkError("本机已限制此设备使用私有中继。请解除本机限制，或改用同一局域网。",
                                code: .blockedLocally)
        }
        let peerAllowsCloud = advertised.map {
            $0.mode == .automatic && $0.transports.contains(.cloud)
        } ?? (relay.mode == .automatic)
        if relay.mode == .automatic, !peerAllowsCloud {
            return MacLinkError("当前实时连接不可用，且对方未允许 iCloud 云盘回退。请检查网络后重试。",
                                code: .cloudFallbackUnavailable)
        }
        if syncHealth.announcement == .failed || syncHealth.announcement == .unknown ||
            syncHealth.announcementError != nil {
            return MacLinkError("iCloud 同步尚未完成，暂时无法确认对方状态。请稍后重试。",
                                code: .syncIncomplete)
        }
        if Date().timeIntervalSince(target.seen) > 210 {
            return MacLinkError("对方设备已离线或云盘同步长时间未更新。请确认对方 Mac 已唤醒并运行寸空间。",
                                code: .peerOffline)
        }
        if let advertised {
            if !advertised.relayConfigured {
                return MacLinkError("对方尚未接入私有中继。请让两台 Mac 接入同一中继，或使用同一局域网。",
                                    code: .relayUnavailable)
            }
            if !advertised.relayOnline {
                return MacLinkError("对方的私有中继当前离线。请确认对方已唤醒并保持中继连接。",
                                    code: .relayUnavailable)
            }
        }
        if relay.endpoint == nil {
            return MacLinkError("本机尚未配置私有中继，且当前无法建立局域网直连。",
                                code: .relayUnavailable)
        }
        if bridge?.status.online != true {
            return MacLinkError("本机私有中继尚未连接。请稍后重试或检查中继配置。",
                                code: .relayUnavailable)
        }
        if request.chunk != nil || advertised?.transports.contains(.relay) == true || target.supportsLive {
            return MacLinkError("私有中继暂不可用，请检查两台 Mac 的中继和局域网连接后重试。",
                                code: .relayUnavailable)
        }
        return MacLinkError("实时连接中断，且当前无法使用 iCloud 云盘回退。请检查两台 Mac 的连接方式后重试。",
                            code: .routeUnavailable)
    }

    private func reconcile(operationID: UUID, peer: MacCloudPeer, request: MacFileRequest,
                           callIssued: Date, plan: MacRoutePlan,
                           deadline: ContinuousClock.Instant) async throws -> MacReconciliation? {
        let query = MacOperationQuery(issued: Date(), originalIssued: callIssued, request: request)
        let data = try identity.seal(query, kind: .operationQuery, to: peer.keys, id: operationID)
        func open(_ bytes: Data) -> MacOperationStatus? {
            guard let packet = try? MacCloudPacket.decode(bytes), packet.id == operationID, packet.from == peer.id else { return nil }
            return try? identity.open(MacOperationStatus.self, packet: packet, kind: .operationStatus,
                                      from: peer.keys, id: operationID)
        }
        let queryIdentity = identity
        let queryKeys = peer.keys
        let canOpen: @Sendable (Data) -> Bool = { bytes in
            guard let packet = try? MacCloudPacket.decode(bytes), packet.id == operationID,
                  packet.from == queryKeys.id else { return false }
            return (try? queryIdentity.open(MacOperationStatus.self, packet: packet, kind: .operationStatus,
                                            from: queryKeys, id: operationID)) != nil
        }
        let remaining = max(0, routeSeconds(ContinuousClock.now.duration(to: deadline)))
        let live = plan.local || plan.relay
        let liveBudget = plan.cloud && live ? min(remaining * 0.6, min(8, remaining)) : remaining
        if live, liveBudget > 0 {
            var queryPlan = plan
            queryPlan.cloud = false
            let outcome = await attemptLive(data, peer: peer,
                                            plan: queryPlan, localSeconds: liveBudget,
                                            relaySeconds: liveBudget, accepts: canOpen)
            if outcome.cancelled || Task.isCancelled { throw CancellationError() }
            if let bytes = outcome.data, let status = open(bytes) {
                return MacReconciliation(status: status, path: outcome.path ?? "实时连接")
            }
        }
        try Task.checkCancellation()
        let cloudBudget = max(0, routeSeconds(ContinuousClock.now.duration(to: deadline)))
        guard plan.cloud, cloudBudget > 0 else { return nil }
        let question = peer.id + "_" + operationID.uuidString + ".inchqry"
        let answer = localID + "_" + operationID.uuidString + ".inchsts"
        do { try drive.publish(data, as: question) }
        catch let error as MacLinkError where error.kind == .driveUnavailable || error.kind == .accountChanged {
            throw error
        } catch {
            throw MacLinkError("无法写入 iCloud 云盘核对请求，请检查同步和可用空间。",
                               code: .syncIncomplete)
        }
        defer { drive.remove(question); drive.remove(answer) }
        while ContinuousClock.now < deadline {
            try check()
            guard relay.mode == .automatic else { throw CancellationError() }
            if drive.uploadStatus(for: question, at: Date()).state == .failed {
                throw MacLinkError("核对请求尚未上传到 iCloud 云盘，请检查网络和云盘可用空间。",
                                   code: .syncIncomplete)
            }
            if let bytes = try drive.read(answer, limit: MacCloudPacket.maxSize), let status = open(bytes) {
                return MacReconciliation(status: status, path: "iCloud 云盘核对")
            }
            let remaining = routeSeconds(ContinuousClock.now.duration(to: deadline))
            guard remaining > 0 else { break }
            try await Task.sleep(for: .seconds(min(0.4, remaining)))
        }
        return nil
    }

    private func recordAttempt(peer: String, at date: Date) {
        var record = connections[peer] ?? .init(path: "尚未连接", lastSuccess: nil)
        record.lastAttempt = date
        connections[peer] = record
        connectionsDirty = true
        _ = trimConnections()
    }

    private func recordSuccess(peer: String, path: String) {
        let now = Date()
        var record = connections[peer] ?? .init(path: path, lastSuccess: now)
        record.path = path
        record.lastSuccess = now
        record.lastAttempt = now
        connections[peer] = record
        paths[peer] = path
        connectionsDirty = true
        let trimmed = trimConnections()
        if trimmed || now.timeIntervalSince(lastConnectionsSave) >= 30 {
            flushConnections()
        }
    }

    private func recordFailure(peer: String, error: MacLinkError) {
        let now = Date()
        var record = connections[peer] ?? .init(path: "尚未连接", lastSuccess: nil)
        record.lastAttempt = now
        record.lastFailure = now
        let code = error.code ?? .general
        record.failureCode = code.rawValue
        record.failureReason = MacLinkError.diagnosticReason(for: code)
        connections[peer] = record
        connectionsDirty = true
        let trimmed = trimConnections()
        if trimmed || now.timeIntervalSince(lastConnectionsSave) >= 30 { flushConnections() }
    }

    private func trimConnections() -> Bool {
        var trimmed = connections.count > 64
        if trimmed {
            let keep = connections.sorted {
                ($0.value.lastAttempt ?? .distantPast) > ($1.value.lastAttempt ?? .distantPast)
            }.prefix(64)
            connections = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        let retainedPaths = connections.compactMapValues { $0.lastSuccess == nil ? nil : $0.path }
        if retainedPaths != paths {
            paths = retainedPaths
            connectionsDirty = true
            trimmed = true
        }
        return trimmed
    }

    private func flushConnections() {
        _ = trimConnections()
        guard connectionsDirty else { return }
        do {
            let packet = try identity.seal(connections, kind: .diagnostics, to: identity.keys, id: UUID())
            try PrivateFile.writeAtomically(packet, to: connectionsURL)
            connectionsDirty = false
            lastConnectionsSave = Date()
        } catch {
            // Diagnostics must never block transfer, authorization or shutdown.
        }
    }
}

private nonisolated struct MacRoutePlan: Sendable {
    var local = false
    var relay = false
    var cloud = false
    var localBlocked = false
    var peerBlocked = false
}

private nonisolated struct MacRouteOutcome: Sendable {
    var data: Data?
    var path: String?
    var timedOut = false
    var cancelled = false

    static func success(_ data: Data, path: String) -> Self {
        .init(data: data, path: path)
    }
    static func timeout() -> Self { .init(timedOut: true) }
    static func cancellation() -> Self { .init(cancelled: true) }
    static let failed = Self()
}

private nonisolated struct MacReconciliation: Sendable {
    let status: MacOperationStatus
    let path: String
}

private nonisolated func routeSeconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1_000_000_000_000_000_000
}

private actor MacAttemptRace<Value: Sendable> {
    private var resolved = false
    private var value: Value?
    private var continuation: CheckedContinuation<Value, Never>?

    func wait() async -> Value {
        if resolved, let value { return value }
        return await withCheckedContinuation { continuation in
            if resolved, let value {
                continuation.resume(returning: value)
            } else {
                self.continuation = continuation
            }
        }
    }

    func resolve(_ value: Value) {
        guard !resolved else { return }
        resolved = true
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: value)
        } else {
            self.value = value
        }
    }
}

private nonisolated func boundedAttempt(
    timeout: TimeInterval,
    operation: @escaping @Sendable () async -> MacRouteOutcome
) async -> MacRouteOutcome {
    guard timeout.isFinite, timeout > 0 else { return .timeout() }
    let race = MacAttemptRace<MacRouteOutcome>()
    let worker = Task.detached(priority: .userInitiated) { () -> Void in
        await race.resolve(operation())
    }
    let timer = Task.detached(priority: .utility) { () -> Void in
        do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
        await race.resolve(.timeout())
    }
    let result = await withTaskCancellationHandler {
        await race.wait()
    } onCancel: {
        worker.cancel()
        timer.cancel()
        Task { await race.resolve(.cancellation()) }
    }
    worker.cancel()
    timer.cancel()
    return result
}

private nonisolated func directAttempt(
    _ direct: @escaping MacCloudSession.Direct, data: Data, peer: String,
    timeout: TimeInterval, accepts: @escaping @Sendable (Data) -> Bool
) async -> MacRouteOutcome {
    await boundedAttempt(timeout: timeout) {
        do {
            let result = try await direct(data, peer)
            guard accepts(result) else { return .failed }
            return .success(result, path: "局域网直连")
        } catch is CancellationError {
            return .cancellation()
        } catch let error as MacLinkError where error.code == .timeout {
            return .timeout()
        } catch {
            return .failed
        }
    }
}

private nonisolated func relayAttempt(
    _ bridge: MacRelayBridge, data: Data, peer: String,
    timeout: TimeInterval, accepts: @escaping @Sendable (Data) -> Bool
) async -> MacRouteOutcome {
    await boundedAttempt(timeout: timeout) {
        let started = ContinuousClock.now
        do {
            let result = try await bridge.exchange(data, peer: peer, timeout: timeout)
            guard accepts(result) else { return .failed }
            let path = bridge.status.routes[peer] == "relay" ? "私有中继" : "WebRTC 直连"
            return .success(result, path: path)
        } catch is CancellationError {
            return .cancellation()
        } catch let error as MacLinkError where error.code == .timeout {
            return .timeout()
        } catch {
            let elapsed = routeSeconds(started.duration(to: .now))
            return elapsed >= timeout * 0.9 ? .timeout() : .failed
        }
    }
}

private nonisolated struct MacLiveCall: Codable {
    let issued: Date
    let payload: Data
}

private nonisolated struct MacLiveReply: Codable {
    var payload: Data?
    var error: String?
}

extension MacCloudSession {
    func deploy(_ endpoint: MacRelayEndpoint?, serverID: UUID?) throws -> MacCloudSnapshot {
        try check()
        guard (endpoint == nil) == (serverID == nil) else { throw MacLinkError("部署结果缺少服务器信息。") }
        var next = relay
        if next.endpoint?.pin != endpoint?.pin { next.revoked = [] }
        next.endpoint = try endpoint?.validated()
        // Keep the issuer marker when uninstalling so peers receive a signed revocation.
        next.serverID = serverID ?? relay.serverID
        next.issuer = nil
        next.issued = Date()
        if endpoint == nil, next.mode == .relay { next.mode = .automatic }
        try storeRelay(next)
        return try poll(force: true)
    }

    func setMode(_ mode: MacRelayMode) throws -> MacCloudSnapshot {
        try check()
        guard mode != .relay || relay.endpoint != nil else { throw MacLinkError("请先部署或同步私有中继。") }
        var next = relay
        next.mode = mode
        try storeRelay(next)
        return try poll(force: true)
    }

    func setBlocked(_ blocked: Bool, peerID: String, onServer: Bool = false) throws -> MacCloudSnapshot {
        try check()
        guard MacNearbyChannel.serviceName(peerID) != nil, peerID != localID else { throw MacLinkError("无效的设备标识。") }
        var next = relay
        if onServer {
            guard next.distributes else { throw MacLinkError("请在管理此中继的 Mac 上更新设备授权。") }
            if blocked { next.revoked.insert(peerID) } else { next.revoked.remove(peerID) }
            next.issued = Date()
        } else {
            if blocked { next.blocked.insert(peerID) } else { next.blocked.remove(peerID) }
        }
        try storeRelay(next)
        return try poll(force: true)
    }

    private func storeRelay(_ options: MacRelayOptions) throws {
        let data = try identity.seal(options, kind: .settings, to: identity.keys, id: UUID())
        try PrivateFile.writeAtomically(data, to: relayURL)
        relay = options
        lanFailed.removeAll()
        lastPublish = .distantPast
        try updateBridge()
    }

    private func updateBridge() throws {
        guard let bridge else { return }
        let online = Set(peers.filter(\.supportsLive).map(\.id)).subtracting(relay.blocked).subtracting(relay.revoked)
        bridge.configure(localID: localID, endpoint: try relay.configuration(localID: localID),
                         forceRelay: relay.mode == .relay, peers: online) { [weak self] bytes, origin in
            await self?.respondLive(bytes, via: origin)
        }
    }

    func assistRequest(_ payload: Data, to peer: MacCloudPeer, timeout: Duration = .seconds(24)) async throws -> Data {
        do {
            return try await assistRequestInternal(payload, to: peer, timeout: timeout)
        } catch let error as MacLinkError {
            if !Task.isCancelled { recordFailure(peer: peer.id, error: error) }
            throw error
        } catch is CancellationError {
            throw CancellationError()
        }
    }

    private func assistRequestInternal(_ payload: Data, to peer: MacCloudPeer, timeout: Duration) async throws -> Data {
        try check()
        guard let target = peers.first(where: { $0.keys == peer.keys }) else {
            throw MacLinkError("对方设备信息已变化，请刷新后重试。", code: .peerOffline)
        }
        guard target.supportsLive, payload.count <= 3 * 1024 * 1024 else {
            throw MacLinkError("请确认两台 Mac 已更新寸空间，并已开启「我的 Mac」。", code: .peerUnsupported)
        }
        let seconds = routeSeconds(timeout)
        guard seconds.isFinite, seconds > 0 else { throw MacLinkError("连接已超时。", code: .timeout) }
        let plan = routePlan(to: target, request: MacFileRequest(action: .list, shareID: UUID()))
        guard plan.local || plan.relay else { throw routeFailure(plan: plan, target: target,
                                                                 request: MacFileRequest(action: .list, shareID: UUID())) }
        let id = UUID()
        let packet = try identity.seal(MacLiveCall(issued: Date(), payload: payload), kind: .assist, to: peer.keys, id: id)
        recordAttempt(peer: target.id, at: Date())
        let assistIdentity = identity
        let assistKeys = peer.keys
        let canOpenAssist: @Sendable (Data) -> Bool = { bytes in
            guard let replyPacket = try? MacCloudPacket.decode(bytes),
                  replyPacket.id == id, replyPacket.from == assistKeys.id else { return false }
            return (try? assistIdentity.open(MacLiveReply.self, packet: replyPacket, kind: .assistReply,
                                             from: assistKeys, id: id)) != nil
        }
        let outcome = await attemptLive(packet, peer: target, plan: plan,
                                        localSeconds: seconds, relaySeconds: seconds,
                                        accepts: canOpenAssist)
        if outcome.cancelled || Task.isCancelled { throw CancellationError() }
        guard let data = outcome.data else {
            if outcome.timedOut {
                throw MacLinkError("实时连接超时。请确认两台 Mac 已唤醒，异地使用时请在「公网连接」中检查私有中继。",
                                   code: .timeout)
            }
            throw routeFailure(plan: plan, target: target, request: MacFileRequest(action: .list, shareID: UUID()))
        }
        let reply = try identity.open(MacLiveReply.self, packet: MacCloudPacket.decode(data), kind: .assistReply, from: peer.keys, id: id)
        guard let result = reply.payload, result.count <= 3 * 1024 * 1024 else {
            throw MacLinkError(String((reply.error ?? "对方未允许协助。").prefix(200)), code: .routeUnavailable)
        }
        recordSuccess(peer: target.id, path: outcome.path ?? "实时连接")
        return result
    }

    func respondLive(_ data: Data, via sender: String?) async -> Data? {
        guard (try? check()) != nil, let packet = try? MacCloudPacket.decode(data) else { return nil }
        if let sender {
            guard relay.mode != .local, !relay.blocked.contains(sender), !relay.revoked.contains(sender), sender == packet.from else { return nil }
        } else if relay.mode == .relay { return nil }
        if packet.purpose != .assist { return respond(to: data, decoded: packet) }
        guard let assist, let peer = peers.first(where: { $0.id == packet.from && $0.supportsLive }),
              let call = try? identity.open(MacLiveCall.self, packet: packet, kind: .assist, from: peer.keys, id: packet.id),
              call.payload.count <= 3 * 1024 * 1024, abs(call.issued.timeIntervalSinceNow) <= 30 else { return nil }
        if assistNonces.count >= 2048 { assistNonces = assistNonces.filter { $0.value.timeIntervalSinceNow > -65 } }
        guard assistNonces.count < 4096, assistNonces[packet.id] == nil else { return nil }
        assistNonces[packet.id] = Date()
        let reply: MacLiveReply
        do {
            let bytes = try await assist(call.payload, peer)
            guard bytes.count <= 3 * 1024 * 1024 else { return nil }
            reply = MacLiveReply(payload: bytes)
        } catch { reply = MacLiveReply(error: (error as? MacLinkError)?.message ?? "未能建立协助，请检查对方的授权。") }
        guard (try? check()) != nil else { return nil }
        return try? identity.seal(reply, kind: .assistReply, to: peer.keys, id: packet.id)
    }
}
