import Foundation
import Observation

/// A card lives exactly as long as one consent decision. A new call (even with the
/// same arguments), a different release of data or a retry gets a new identity.
@MainActor @Observable
final class AIChatApproval: Identifiable {
    enum Decision { case allow(AIChatToolTarget?), deny, cancel, expired }
    let id = UUID()
    let requestID: UUID
    let recordID: UUID
    let action: AIChatToolAction
    let model: AIChatModel
    let preview: String?
    var choosingPermissions = false
    var manage = true
    var share = true
    var plan: AIConfigPlan?
    var selectionOnly = false
    var target: AIChatToolTarget? {
        didSet { acknowledged = false }
    }
    var acknowledged = false
    var targetError: String?
    var choices: [AIChatToolTarget]?
    @ObservationIgnored var selectionID: UUID?
    @ObservationIgnored private var continuation: CheckedContinuation<Decision, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    init(request: AIChatGeneration, recordID: UUID, action: AIChatToolAction, model: AIChatModel, preview: String?) {
        requestID = request.requestID
        self.recordID = recordID
        self.action = action
        self.model = model
        self.preview = preview
    }

    var acknowledgement: String? {
        guard preview == nil else { return nil }
        switch action.tool {
        case .archiveOrganize: return "同意将文件名、目录、元数据、关键词和整理偏好发送给归档模型"
        case .syncRun: return "我已核对传输方向，允许覆盖本机同名文件"
        case .syncResume: return "我同意按所选计划持续同步，可能覆盖本机同名文件"
        default: return nil
        }
    }

    var canApprove: Bool {
        if choosingPermissions { return false }
        if let plan { return !plan.needsSelection }
        if preview != nil { return true }
        guard acknowledgement == nil || acknowledged else { return false }
        if action.tool == .archiveOrganize {
            guard case .archive(let item, _) = target, item.disclosure?.isEmpty == false else { return false }
        }
        switch action.tool.resource {
        case .none: return target == nil
        case .zip, .app: return target?.matches(action.tool) == true
        default:
            guard let target, target.matches(action.tool) else { return false }
            return choices?.contains(target) == true
        }
    }

    func wait(timeout: Duration) async -> Decision {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.finish(.expired)
            }
        }
    }

    func finish(_ decision: Decision) {
        expiry?.cancel()
        expiry = nil
        continuation?.resume(returning: decision)
        continuation = nil
    }
}

extension AIChatStore {
    private func isCurrent(_ approval: AIChatApproval, in chat: AIChatSession) -> Bool {
        selected === chat && chat.approval === approval && chat.generation?.requestID == approval.requestID
            && chat.generation?.matches(chat) == true
    }

    func setPermissions(_ approval: AIChatApproval, in chat: AIChatSession, automatic: Bool) {
        guard isCurrent(approval, in: chat), approval.choosingPermissions, let service,
              service.isAvailable(approval.model), chat.info.model == approval.model else { return }
        let permissions = service.settings.chatPermissions
        guard permissions.needsChoice(for: approval.model) else {
            respond(to: approval, in: chat, allow: false)
            return
        }
        if automatic {
            permissions.configure(manage: permissions.mode == .undecided ? approval.manage : permissions.manages,
                                  share: approval.share, for: approval.model)
        } else { permissions.askEveryTime() }
    }

    // A choice in Settings or in a second conversation also resolves the matching setup cards.
    func resumePermissionChoices() {
        guard let permissions = service?.settings.chatPermissions else { return }
        for session in sessions {
            guard let waiting = session.approval, waiting.choosingPermissions,
                  !permissions.needsChoice(for: waiting.model) else { continue }
            session.approval = nil
            waiting.finish(.allow(nil))
            session.generation?.setPetPhase(.thinking, in: session)
        }
    }

    func respond(to approval: AIChatApproval, in chat: AIChatSession, allow: Bool) {
        guard isCurrent(approval, in: chat), !allow || approval.canApprove else { return }
        chat.approval = nil
        approval.finish(allow ? .allow(approval.target) : .deny)
    }

    func loadTargets(for approval: AIChatApproval, in chat: AIChatSession) async {
        guard isCurrent(approval, in: chat), approval.preview == nil, let executor = toolExecutor,
              chat.availableTools.contains(approval.action.tool), service?.isAvailable(approval.model) == true else { return }
        approval.target = nil
        approval.choices = nil
        approval.targetError = nil
        let id = UUID()
        approval.selectionID = id
        do {
            let choices = try await executor.targets(for: approval.action.tool)
            guard !Task.isCancelled, isCurrent(approval, in: chat), approval.selectionID == id,
                  executor === toolExecutor, chat.availableTools.contains(approval.action.tool),
                  service?.isAvailable(approval.model) == true else { return }
            approval.choices = choices
            approval.targetError = choices.isEmpty ? (executor.unavailableReason(for: approval.action.tool)
                ?? "没有符合条件的目标，请在对应工具中检查配置和状态。") : nil
        } catch {
            guard !Task.isCancelled, isCurrent(approval, in: chat), approval.selectionID == id else { return }
            approval.choices = nil
            approval.targetError = AIChatToolError.unavailable.localizedDescription
        }
    }

    func selectZIP(_ url: URL, for approval: AIChatApproval, in chat: AIChatSession) async {
        guard isCurrent(approval, in: chat), approval.preview == nil, approval.action.tool.resource == .zip,
              chat.availableTools.contains(approval.action.tool), service?.isAvailable(approval.model) == true else { return }
        approval.target = nil
        approval.targetError = nil
        let id = UUID()
        approval.selectionID = id
        let result = await Task.detached { try AIChatZIP(url: url) }.result
        guard isCurrent(approval, in: chat), approval.selectionID == id else { return }
        switch result {
        case .success(let zip): approval.target = .zip(zip)
        case .failure(let error): approval.targetError = (error as? AIChatZIP.Failure ?? .invalid).localizedDescription
        }
    }

    func selectApplication(_ url: URL, for approval: AIChatApproval, in chat: AIChatSession) async {
        guard isCurrent(approval, in: chat), approval.preview == nil, approval.action.tool.resource == .app,
              chat.availableTools.contains(approval.action.tool), service?.isAvailable(approval.model) == true else { return }
        approval.target = nil
        approval.targetError = nil
        let id = UUID()
        approval.selectionID = id
        let app = await Task.detached { try? AIChatAppSelection(url: url) }.value
        guard isCurrent(approval, in: chat), approval.selectionID == id else { return }
        if let app { approval.target = .app(app) }
        else { approval.targetError = "请选择本机的 .app 应用包，不能使用链接。" }
    }

    func consent(_ action: AIChatToolAction, recordID: UUID, preview: String? = nil,
                 setup: Bool = false, plan: AIConfigPlan? = nil, selectionOnly: Bool = false,
                 choices: [AIChatToolTarget]? = nil, target: AIChatToolTarget? = nil,
                 run: AIChatToolRun) async throws -> AIChatApproval.Decision {
        try validate(run)
        let card = AIChatApproval(request: run.request, recordID: recordID, action: action, model: run.model, preview: preview)
        card.choosingPermissions = setup
        card.plan = plan
        card.selectionOnly = selectionOnly
        card.choices = choices
        card.target = target
        run.chat.approval = card
        run.request.setPetPhase(.waiting, in: run.chat)
        let decision = await card.wait(timeout: approvalTimeout)
        if run.chat.approval === card { run.chat.approval = nil }
        run.request.setPetPhase(.thinking, in: run.chat)
        try validate(run)
        switch decision {
        case .expired: throw AIChatToolError.timeout
        case .cancel: throw CancellationError()
        default: return decision
        }
    }
}
