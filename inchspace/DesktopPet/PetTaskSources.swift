import AppKit
import Combine
import Foundation

/// The pet may appear before the workspace. Use the existing stores without opening new connections.
@MainActor
final class PetTaskSources {
    static let shared = PetTaskSources()
    let attached = PassthroughSubject<Void, Never>()
    private weak var servers: ServerManager?
    private weak var files: RemoteFileViewModel?
    private weak var chat: AIChatStore?
    private let aiChanges = PassthroughSubject<AIChatSession, Never>()

    func attach(servers: ServerManager?, files: RemoteFileViewModel?, chat: AIChatStore?) {
        guard self.servers !== servers || self.files !== files || self.chat !== chat else { return }
        self.servers = servers
        self.files = files
        self.chat = chat
        attached.send()
    }

    func aiChanged(_ session: AIChatSession) { aiChanges.send(session) }

    func open(_ activity: PetActivity, sink: PetAlertSink) {
        guard sink.isEnabled(activity.kind) else { return }
        switch activity.kind {
        case .transferProgress:
            guard let files else { return }
            let generation = files.connectionGeneration
            sink.open(.remoteFiles) { [weak files] in
                if files?.connectionGeneration == generation { files?.showsTransfers = true }
            }
        case .aiActivity:
            guard let chat, let session = chat.sessions.first(where: { $0.id.uuidString == activity.id }) else { return }
            sink.open(.aiChat) { [weak chat, weak session] in
                if let session { chat?.select(session) }
            }
        default: break
        }
    }

    func observe(kind: PetAlertKind, sink: PetAlertSink) -> AnyCancellable? {
        switch kind {
        case .servers:
            guard let servers else {
                sink.status(kind, "打开寸空间主窗口后可接收检测结果。")
                return nil
            }
            return servers.$didBootstrap.combineLatest(servers.$periodicChecksEnabled, servers.$servers.map(\.isEmpty).removeDuplicates())
                .sink { [weak sink] loaded, periodic, empty in
                    let hint: String?
                    if empty { hint = "尚未添加服务器，已打开的 SSH 会话可独立提醒。" }
                    else if !loaded { hint = "请在「服务器」页面启动状态检测。已打开的 SSH 会话可独立提醒。" }
                    else if !periodic { hint = "服务器定时检测未开启，仅接收 SSH 断线和手动检测结果。" }
                    else { hint = nil }
                    sink?.status(.servers, hint)
                }
        case .aiApproval:
            guard let chat else { return nil }
            let approvals = PetPendingApprovals(store: chat, sink: sink)
            approvals.update()
            return aiChanges.sink { [approvals] _ in approvals.update() }
        case .aiActivity:
            guard let chat else { return nil }
            let update: (AIChatSession) -> Void = { [weak sink, weak chat] session in
                guard let sink, let chat else { return }
                guard chat.sessions.contains(where: { $0 === session }) else { return }
                session.updatePetActivity(sink: sink)
            }
            chat.sessions.filter { $0.generation != nil }.forEach(update)
            return aiChanges.sink(receiveValue: update)
        case .transferProgress, .transferNearEnd:
            guard let files else { return nil }
            var tracker = PetTransferTracker()
            return files.transfers.$transfers.combineLatest(files.$connectionGeneration)
                .sink { [weak files, weak sink] rows, generation in
                    guard let files, let sink else { return }
                    let running = rows.filter { $0.connectionGeneration == generation && $0.state == .transferring }
                    if kind == .transferProgress {
                        let summary = PetTransferTracker.summary(running)
                        sink.setActivity(.transferProgress, id: "remote", title: summary?.title,
                                         fraction: summary?.fraction, open: .remoteFiles, mood: .transfer)
                    } else {
                        // @Published notifies before assignment. Validate actions against the committed rows.
                        let previousCount = tracker.announcedCount
                        let nearEnd = tracker.nearEnd(running)
                        guard !nearEnd.isEmpty || previousCount != tracker.announcedCount else { return }
                        Task { @MainActor [weak files, weak sink] in
                            guard let files, let sink, sink.isEnabled(kind) else { return }
                            sink.pruneInvalid()
                            for row in nearEnd {
                                guard let current = files.transfers.transfers.first(where: {
                                    $0.attemptID == row.attemptID && $0.state == .transferring && $0.progress >= 0.9 && $0.progress < 1
                                }) else {
                                    tracker.forget(row.attemptID)
                                    continue
                                }
                                files.notifyNearEnd(current, sink: sink)
                            }
                        }
                    }
                }
        default: return nil
        }
    }
}

@MainActor
private final class PetPendingApprovals {
    private weak var store: AIChatStore?
    private weak var sink: PetAlertSink?
    private var announced = Set<UUID>()
    private var timer: AnyCancellable?

    init(store: AIChatStore, sink: PetAlertSink) {
        self.store = store
        self.sink = sink
    }

    func update() {
        guard let store, let sink else { timer = nil; return }
        sink.pruneInvalid()
        let waiting = store.sessions.filter { $0.approval != nil }
        announced.formIntersection(waiting.compactMap { $0.approval?.id })
        guard !waiting.isEmpty else { timer = nil; return }
        for chat in waiting {
            guard let approval = chat.approval, !store.showingApproval(in: chat), announced.insert(approval.id).inserted else { continue }
            store.notifyApproval(approval, in: chat, sink: sink)
        }
        // A card can be visible first and need a reminder only after the user switches away.
        if timer == nil {
            timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.update() }
        }
    }
}

extension AIChatSession {
    func updatePetActivity(sink: PetAlertSink) {
        let phase = generation?.petPhase
        let mood: PetMood = switch phase {
        case .thinking: .thinking
        case .executing: .working
        case .waiting: .approval
        default: .busy
        }
        sink.setActivity(.aiActivity, id: id.uuidString, title: phase?.rawValue, open: .aiChat, mood: mood)
    }
}

extension AIChatStore {
    fileprivate func showingApproval(in chat: AIChatSession) -> Bool {
        selected === chat && NSApp.isActive && NSApp.mainWindow?.isVisible == true
            && UserDefaults.standard.string(forKey: "navigation.destination") == SidebarDestination.aiChat.rawValue
    }

    func notifyApproval(_ approval: AIChatApproval, in chat: AIChatSession, sink: PetAlertSink) {
        let valid: @MainActor () -> Bool = { [weak self, weak chat, weak approval] in
            guard let chat, let approval, chat.generation?.requestID == approval.requestID,
                  chat.approval === approval else { return false }
            return self?.sessions.contains(where: { $0 === chat }) == true
        }
        let detail = approval.preview == nil ? "请在原对话中核对操作和目标。" : "请在原对话中核对要分享的结果。"
        sink.post(PetAlert(kind: .aiApproval, title: "AI 正在等你确认", detail: detail, mood: .approval,
                           actions: [PetAlertAction("去核对") { [weak self, weak chat, weak sink] in
            guard valid() else { return }
            sink?.open(.aiChat) {
                if let chat, valid() { self?.select(chat) }
            }
        }], isValid: { [weak self, weak chat] in
            guard let chat else { return false }
            return valid() && self?.showingApproval(in: chat) == false
        }))
    }
}

struct PetTransferTracker {
    private var announced = Set<UUID>()
    var announcedCount: Int { announced.count }
    static let largeBytes: Int64 = 100 * 1024 * 1024
    static func summary(_ running: [FileTransfer]) -> (title: String, fraction: Double?)? {
        guard let first = running.first else { return nil }
        let title = running.count == 1 ? (first.direction == .upload ? "正在上传" : "正在下载") : "正在传输 \(running.count) 项"
        guard running.allSatisfy({ $0.totalBytes > 0 }) else { return (title, nil) }
        let bytes = running.reduce(0.0) { $0 + Double($1.transferredBytes) }
        let total = running.reduce(0.0) { $0 + Double($1.totalBytes) }
        return (title, min(1, max(0, bytes / total)))
    }

    mutating func nearEnd(_ running: [FileTransfer]) -> [FileTransfer] {
        announced.formIntersection(running.map(\.attemptID))
        return running.filter {
            $0.totalBytes >= Self.largeBytes && $0.progress >= 0.9 && $0.progress < 1 && announced.insert($0.attemptID).inserted
        }
    }

    mutating func forget(_ attemptID: UUID) { announced.remove(attemptID) }
}

extension RemoteFileViewModel {
    func notifyNearEnd(_ row: FileTransfer, sink: PetAlertSink) {
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self, connectionGeneration == row.connectionGeneration else { return false }
            return transfers.transfers.contains {
                $0.attemptID == row.attemptID && $0.state == .transferring && $0.progress >= 0.9 && $0.progress < 1
            }
        }
        let title = row.direction == .upload ? "大文件即将上传完成" : "大文件即将下载完成"
        sink.post(PetAlert(kind: .transferNearEnd, title: title, detail: row.filename, mood: .busy,
                           actions: [PetAlertAction("查看传输") { [weak self, weak sink] in
            sink?.open(.remoteFiles) { if valid() { self?.showsTransfers = true } }
        }], isValid: valid))
    }
}
