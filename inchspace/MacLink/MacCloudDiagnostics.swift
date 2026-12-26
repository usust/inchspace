import Foundation

nonisolated struct MacCloudConnectionRecord: Codable, Equatable, Sendable {
    var path: String
    var lastSuccess: Date?
    var lastAttempt: Date?
    var lastFailure: Date?
    var failureCode: String?
    var failureReason: String?

    func sanitized() -> Self {
        var value = self
        if let stored = failureCode, let code = MacLinkError.Code(rawValue: stored) {
            value.failureCode = code.rawValue
            value.failureReason = MacLinkError.diagnosticReason(for: code)
        } else if lastFailure != nil {
            value.failureCode = MacLinkError.Code.general.rawValue
            value.failureReason = MacLinkError.diagnosticReason(for: .general)
        } else {
            value.failureCode = nil
            value.failureReason = nil
        }
        return value
    }
}

nonisolated enum MacCloudUploadState: String, Codable, Equatable, Sendable {
    case unknown
    case waiting
    case uploaded
    case failed
    case unavailable
}

nonisolated struct MacCloudSyncHealth: Equatable, Sendable {
    var announcement = MacCloudUploadState.unknown
    var announcementError: String?
    var lastPublished: Date?
    var pendingRequests = 0
    var lastSuccess: Date?
    var lastError: String?
    var lastErrorAt: Date?
    var consecutiveFailures = 0

    var isPersistentFailure: Bool { consecutiveFailures >= 3 }
}

nonisolated extension MacLinkError {
    var diagnosticReason: String {
        Self.diagnosticReason(for: code)
    }

    static func diagnosticReason(for code: Code?) -> String {
        switch code {
        case .peerOffline: "对方设备离线或同步信息已过期。"
        case .localOnly: "本机当前仅允许局域网连接。"
        case .peerLocalOnly: "对方当前仅允许局域网连接。"
        case .forcedRelay: "当前要求使用私有中继，但中继连接不可用。"
        case .blockedByPeer: "对方限制了本机的连接。"
        case .blockedLocally: "本机已限制此设备使用私有中继。"
        case .relayUnavailable: "私有中继未配置、未接入或离线。"
        case .syncIncomplete: "iCloud 同步尚未完成，请稍后重试。"
        case .cloudFallbackUnavailable: "当前路径不可用，且无法使用 iCloud 云盘回退。"
        case .timeout: "连接超时，请确认双方 Mac 已唤醒并在线。"
        case .routeUnavailable: "实时连接不可用，请检查两台 Mac 的连接方式。"
        case .routeConflict: "双方的连接模式限制不兼容。"
        case .peerUnsupported: "对方版本不支持此操作，请先更新寸空间。"
        case .operationUnknown: "未能确认操作是否已执行，请刷新目录后核对。"
        case .operationNotExecuted: "对方尚未收到本次操作，可以安全重试。"
        case .expiredAnnouncement: "设备公告已过期，请确认对方仍在运行寸空间。"
        case .general, .none: "连接未完成，请检查两台 Mac 的连接方式后重试。"
        }
    }
}
