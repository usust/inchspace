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
    /// Optional so preferences saved before detail authorization existed remain decodable
    /// and fail closed. Only an explicit user choice persists a non-nil value.
    private var storedShowsDetails: Bool?
    var showsDetails: Bool {
        get { storedShowsDetails ?? false }
        set { storedShowsDetails = newValue }
    }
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

    var redacted: PetActivity {
        PetActivity(kind: kind, id: id, title: kind.title, fraction: fraction, open: open, mood: mood)
    }
}

struct PetMissedSummary: Codable, Equatable {
    let kind: PetAlertKind
    let date: Date
    let title: String
    let detail: String
}

struct PetMissed: Identifiable {
    let id = UUID()
    let date: Date
    let alert: PetAlert?
    let mail: PetMailAlerts.Notice?
    let safeTitle: String
    let safeDetail: String
    let summary: PetMissedSummary?

    init(date: Date, alert: PetAlert? = nil, mail: PetMailAlerts.Notice? = nil) {
        self.date = date
        self.alert = alert
        self.mail = mail
        if let alert {
            safeTitle = alert.safeTitle
            safeDetail = alert.safeDetail
            summary = PetMissedSummary(kind: alert.kind, date: date, title: alert.safeTitle, detail: alert.safeDetail)
        } else {
            safeTitle = "邮件提醒"
            safeDetail = "有新的未读邮件，详情已隐藏。"
            summary = nil
        }
    }

    init(summary: PetMissedSummary) {
        date = summary.date
        alert = PetAlert(kind: summary.kind, title: summary.title, detail: summary.detail)
        mail = nil
        safeTitle = summary.title
        safeDetail = summary.detail
        self.summary = summary
    }

    func title(privateMode: Bool, detailsVisible: Bool = false) -> String {
        if privateMode { return "已隐藏内容" }
        if !detailsVisible { return safeDetail.isEmpty ? safeTitle : "\(safeTitle) · \(safeDetail)" }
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

    var safeTitle: String { kind.title }

    var safeDetail: String {
        switch mood {
        case .failure: "操作未完成，请打开寸空间查看。"
        case .offline: "连接状态异常，请打开寸空间查看。"
        case .approval: "有操作等待确认，请回到寸空间核对。"
        case .success: "状态已更新，请打开寸空间查看。"
        case .parcel: "有新文件提醒，请打开寸空间查看。"
        case .busy: "任务状态已更新，请打开寸空间查看。"
        default: "详情已隐藏，请打开寸空间查看。"
        }
    }
}
