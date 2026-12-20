import Foundation

nonisolated struct ScreenSaverDelay: Sendable {
    enum Access { case editable, managed, unavailable }

    // A missing host override inherits the system setting. An explicit zero means never.
    var seconds: Int?
    var inheritedSeconds: Int?
    var access: Access = .editable

    var label: String { seconds.map(Self.timeLabel) ?? defaultLabel }
    var defaultLabel: String { inheritedSeconds.map { "系统默认（\(Self.timeLabel($0))）" } ?? "系统默认" }

    static func timeLabel(_ seconds: Int) -> String {
        if seconds == 0 { return "永不" }
        if seconds < 60 { return "\(seconds) 秒" }
        let minutes = "\(seconds / 60) 分钟"
        return seconds % 60 == 0 ? minutes : "\(minutes) \(seconds % 60) 秒"
    }

    var command: String {
        if let seconds { return "defaults -currentHost write com.apple.screensaver idleTime -int \(seconds)" }
        return "defaults -currentHost delete com.apple.screensaver idleTime"
    }
}

nonisolated struct ScreenSaverPreferences: Sendable {
    static let system = Self(domain: "com.apple.screensaver")
    let domain: String
    private var key: CFString { "idleTime" as CFString }

    func load() -> ScreenSaverDelay {
        let id = domain as CFString
        guard CFPreferencesAppSynchronize(id) else { return ScreenSaverDelay(access: .unavailable) }
        let managed = CFPreferencesAppValueIsForced(key, id)
        let value = managed ? CFPreferencesCopyAppValue(key, id)
                            : CFPreferencesCopyValue(key, id, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        let seconds = value as? Int
        guard value == nil || (seconds ?? -1) >= 0 else { return ScreenSaverDelay(access: .unavailable) }
        let inherited = CFPreferencesCopyValue(key, id, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Int
        return ScreenSaverDelay(seconds: seconds, inheritedSeconds: inherited.flatMap { $0 >= 0 ? $0 : nil },
                                access: managed ? .managed : .editable)
    }

    func validate(_ seconds: Int?) throws {
        if let seconds, !(0...86_400).contains(seconds) {
            throw SystemToolError(message: "屏保等待时间必须在 0 到 1440 分钟之间。")
        }
        guard !CFPreferencesAppValueIsForced(key, domain as CFString) else {
            throw SystemToolError(message: "屏保启动时间由管理员管理，无法修改。")
        }
    }

    func save(_ seconds: Int?) throws {
        try validate(seconds)
        let id = domain as CFString
        CFPreferencesSetValue(key, seconds as NSNumber?, id, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        let synchronized = CFPreferencesSynchronize(id, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        let saved = load()
        guard synchronized, saved.access == .editable, saved.seconds == seconds else {
            throw SystemToolError(message: "未能保存屏保启动时间，请在“系统设置 → 锁定屏幕”中检查。")
        }
    }
}
