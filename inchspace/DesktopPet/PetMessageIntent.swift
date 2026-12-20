import AppIntents
import AppKit

/// External automations can relay a short, user-selected notification. No cross-app notification access.
nonisolated enum PetMessageApp: String, AppEnum {
    case wechat, qq, feishu, messages
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "消息来源" }
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
        [.wechat: "微信", .qq: "QQ", .feishu: "飞书", .messages: "信息与短信"]
    }
    var bundleIDs: [String] {
        switch self {
        case .wechat: ["com.tencent.xinWeChat", "com.tencent.WeChat"]
        case .qq: ["com.tencent.qq", "com.tencent.qq.mac"]
        case .feishu: ["com.electron.lark", "com.bytedance.lark"]
        case .messages: ["com.apple.MobileSMS", "com.apple.iChat"]
        }
    }

    @MainActor
    func deliver(_ text: String?, to sink: PetAlertSink) -> Bool {
        guard let kind = PetAlertKind(rawValue: rawValue), sink.isEnabled(kind), !sink.quiet else { return false }
        let summary = String((text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(90))
        sink.post(PetAlert(kind: kind, title: "\(kind.title)有新消息", detail: summary,
                           symbol: kind.symbol, mood: .letter, actions: [PetAlertAction("打开应用") {
            let workspace = NSWorkspace.shared
            guard let app = bundleIDs.compactMap({ workspace.urlForApplication(withBundleIdentifier: $0) }).first,
                  workspace.open(app) else { throw CocoaError(.fileNoSuchFile) }
        }]))
        return true
    }
}

struct PetMessageIntent: AppIntent {
    static var title: LocalizedStringResource { "让桌面宠物显示消息" }
    static var description: IntentDescription { "将选定的消息摘要交给寸空间。需要先开启桌面宠物及对应来源的提醒。" }
    static var openAppWhenRun: Bool { false }

    @Parameter(title: "消息来源") var source: PetMessageApp
    @Parameter(title: "消息摘要") var summary: String?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: source.deliver(summary, to: PetAlertSink.shared))
    }
}
