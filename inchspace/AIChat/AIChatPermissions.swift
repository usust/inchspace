import Foundation
import Observation

/// Application policy is separate from conversations and individual tool approvals.
@MainActor @Observable
final class AIChatPermissions {
    enum Mode: String, Codable { case undecided, automatic, ask }
    enum Sharing { case ask, automatic, local }
    enum Decision { case execute, select, confirm, deny }

    nonisolated struct Destination: Codable, Hashable {
        let profile: String
        let service: String
        let address: String
        let local: Bool

        init(_ model: AIChatModel) {
            profile = model.providerID
            service = model.configuration.service.rawValue
            address = model.address
            local = model.isLocal
        }
    }

    struct Grant: Codable {
        let destination: Destination
        let share: Bool
    }

    private struct Policy: Codable {
        var mode = Mode.undecided
        var manage = false
        var grants: [Grant] = []
    }

    private let key = "aiChat.permissions.v1"
    private let defaults: UserDefaults
    private var policy: Policy
    @ObservationIgnored var onRevoke: ((Destination?) -> Void)?
    @ObservationIgnored var onChoice: (() -> Void)?
    var mode: Mode { policy.mode }
    var manages: Bool { mode == .automatic && policy.manage }
    var grants: [Grant] { policy.grants }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        policy = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Policy.self, from: $0) } ?? Policy()
    }

    func sharing(for model: AIChatModel) -> Sharing {
        guard mode == .automatic else { return .ask }
        return grants.first { $0.destination == Destination(model) }?.share == true ? .automatic : .local
    }

    func needsChoice(for model: AIChatModel) -> Bool {
        mode == .undecided || (mode == .automatic && !grants.contains { $0.destination == Destination(model) })
    }

    func configure(manage: Bool, share: Bool, for model: AIChatModel?) {
        var next = policy
        next.mode = .automatic
        next.manage = manage
        if let model {
            let destination = Destination(model)
            next.grants.removeAll { $0.destination == destination }
            next.grants.append(Grant(destination: destination, share: share))
        }
        save(next)
    }

    func forget(_ destination: Destination) {
        var next = policy
        next.grants.removeAll { $0.destination == destination }
        save(next)
    }

    func askEveryTime() { save(Policy(mode: .ask)) }

    private func save(_ value: Policy) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let revokeAll = mode == .automatic && (value.mode != .automatic || manages && !value.manage)
        let revoked = grants.filter { grant in
            !value.grants.contains { $0.destination == grant.destination && (!grant.share || $0.share) }
        }
        defaults.set(data, forKey: key)
        policy = value
        if revokeAll { onRevoke?(nil) }
        else { for grant in revoked { onRevoke?(grant.destination) } }
        onChoice?()
    }

    func decision(for action: AIChatToolAction, question: String, needsTarget: Bool, risk: Bool) -> Decision {
        if action.tool.isOperation && Self.previewOnly(question) { return .deny }
        guard manages else { return .confirm }
        if action.tool == .updateSettings || action.tool == .undoSettings {
            guard Self.requestsChange(question, undo: action.tool == .undoSettings) else { return .confirm }
            if risk { return .confirm }
        } else if action.tool.isOperation { return .confirm }
        return needsTarget ? .select : .execute
    }

    // These are conservative vetoes. Unrecognized requests still need a native confirmation.
    static func previewOnly(_ text: String) -> Bool {
        func matches(_ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        if matches(#"不(?:要|用|许|需|可|必).{0,12}(?:动|改|修|执|写|保存|设置|调|操作|应用|重启|启动|删除|变更|关|开|停|切换|撤销|更新|传输|同步)"#) ||
            matches(#"(?:先别|(?<![识特类区告性个])别)(?:再|去|帮我|请|把|将|动|改|修|删|清|关|开|设|调|操|执|写|保|存|应|重|启|停|切|撤|更|传|同)"#) ||
            matches(#"(?:仅仅?|只)(?:看|读|查|问|说明|解释|告诉|想知道|想了解|要建议|要步骤)|怎么(?:样)?(?:才?能|可以|去)?(?:改|设|调|开|关|操作|撤销)|如何|能不能|可否|是否(?:能|可)|可以.{0,40}吗|假如|如果|模拟"#) ||
            matches(#"\b(?:what if|how (?:to|do|can)|do not|don['’]t|preview|dry[- ]?run|read[- ]?only|explain|summarize|translate)\b"#) { return true }
        if matches("预览") && !matches("预览.{0,40}(?:然后|再|之后|接着)(?:帮我|请|进行)?(?:改|调|设|清理|执行|创建|启用|关闭)") { return true }
        return matches(#"(?:是多少|是什么|有哪些|有多少|几[行列]|有没有|吗[？?]?$)|^\s*(?:请|帮我|请帮我)?(?:查[看询]|看看|检查|解释|介绍|列出|告诉我|分析|翻译|总结|显示.{0,30}(?:现状|当前|状态|设置))"#) &&
            !matches(#"(?:再|然后|接着|并|顺便)(?:帮我|请|把|将)?.{0,15}(?:改|设置|调到|切换|打开|关闭|执行|清理|启用|停用|启动|恢复|撤销)"#)
    }

    static func requestsChange(_ text: String, undo: Bool) -> Bool {
        let pattern = undo ? #"撤[销回]|还原|恢复.*(?:先前|之前|原来|刚才)|回退|回滚|\b(?:undo|revert)\b"# :
            #"改|设[为成到定]|设置.{0,18}(?:为|成|到)|调[整为到成高低大小]|切换|开启|打开|关闭|启用|禁用|停用|隐藏|显示.{0,8}图标|增[加大]|减[少小]|重置|恢复|还原|换[成为]|命名|创建|新[增建]|添加|移除|删除|置顶|取消|收藏|保存|绑定|关联|移[到入]|归入|分到|加入|保留|清空|更新为|放大|缩小|变[成更]|\b(?:set|change|update|modify|enable|disable|rename|reset|restore|add|create|delete|remove|increase|decrease|switch|turn|make)\b"#
        return !previewOnly(text) && text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
