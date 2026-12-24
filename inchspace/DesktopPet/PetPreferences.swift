import AppKit

enum PetShortcut: String, Codable, CaseIterable {
    case none = "关闭", greet = "打招呼", launchpad = "启动台", translate = "截图翻译", clipboard = "识别剪贴板"
    case terminal = "终端", chat = "AI 对话", favorites = "收藏的工具", focus = "专注计时", countdown = "倒计时"
    case mute = "临时静音", privacy = "只显示图标", character = "切换宠物", posture = "切换姿势"
    case settings = "桌面宠物设置", hide = "收起宠物"

    static var gestures: [Self] { allCases.filter { ![.favorites, .character, .posture, .mute, .hide].contains($0) } }
}

struct PetPreferences: Codable, Equatable {
    var prioritize = true
    var merge = true
    var mergeScreenshots = true
    var mergeMail = true
    var keepMissed = false
    var privateMode = false
    var importantOnly = false
    var drag = true
    var hoverInfo = true
    var tap = PetShortcut.greet
    var doubleTap = PetShortcut.none
    var menu: Set<PetShortcut> = [.settings, .hide, .launchpad, .translate, .terminal, .chat, .favorites, .mute, .privacy,
                                  .character, .posture, .focus, .countdown, .clipboard]
    var focusMinutes = 25
    var restMinutes = 5
    var countdownMinutes = 10
    var waterMinutes = 45
    var eyeMinutes = 20
    var stretchMinutes = 90
    var dockToWindow = false

    private static let key = "desktopPet.preferences.v1"
    func save(to defaults: UserDefaults) { defaults.set(try? JSONEncoder().encode(self), forKey: Self.key) }
    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key), let settings = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return settings
    }
}

struct PetActivity: Equatable {
    let kind: PetAlertKind
    let id: String
    let title: String
    let fraction: Double?
    let open: SidebarDestination?
    let mood: PetMood

    var description: String {
        if let fraction { return "\(title) · \(Int(fraction * 100))%" }
        return title
    }
}

struct PetMissed: Identifiable {
    let id = UUID()
    let date: Date
    let alert: PetAlert?
    let mail: PetMailAlerts.Notice?

    func title(privateMode: Bool) -> String {
        if privateMode { return "已隐藏内容" }
        if case let .message(letter) = mail { return "邮件 · \(letter.sender) · \(letter.subject)" }
        guard let alert else { return "提醒" }
        return alert.detail.isEmpty ? alert.title : "\(alert.title) · \(alert.detail)"
    }
}

extension PetAlert {
    /// Higher values can interrupt ordinary alerts. Never interrupt a button under the pointer.
    var priority: Int {
        if kind.interactive { return 6 }
        if kind == .networkHealth { return mood == .offline ? 4 : 2 }
        if [.calendar, .reminders, .servers, .xen, .focus, .countdown].contains(kind) { return 5 }
        if kind == .aiApproval || mood == .failure || kind == .thermal { return 4 }
        if [.headphones, .volume, .display, .battery, .unplugged, .morning, .lateNight].contains(kind) { return 1 }
        return 2
    }

    var rememberable: Bool { !kind.clipboardSource && !kind.interactive && kind != .transferNearEnd }
}
