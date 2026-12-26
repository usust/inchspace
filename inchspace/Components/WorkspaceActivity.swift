import SwiftUI

/// A live view of outstanding work. Keep no second event history or persisted copy of service data.
struct WorkspaceActivity {
    var items: [WorkspaceEntry] = []
    var showAll: () -> Void = {}
    var review: (WorkspaceEntry.Target) -> Void = { _ in }
    var reviewIssue: (WorkspaceEntry.Target) -> Void = { _ in }
    var unread: (WorkspaceEntry.Target) -> Bool = { _ in false }
    var recent: () -> [WorkspaceEntry] = { [] }
    var recordProjectSelection: (UUID) -> Void = { _ in }

    /// Summaries must never contain raw logs, paths, account details or server responses.
    static func reason(_ message: String, fallback: String) -> String {
        let reasons: [([String], String)] = [
            (["权限", "permission denied", "access denied"], "权限不足"),
            (["timeout", "timed out", "超时"], "连接超时"),
            (["认证", "authentication"], "认证失败"),
            (["不存在", "no such file", "not found"], "找不到目标"),
            (["空间不足", "no space"], "空间不足"),
            (["拒绝连接", "connection refused"], "连接被拒绝")
        ]
        return reasons.first { tokens, _ in tokens.contains { message.localizedCaseInsensitiveContains($0) } }?.1 ?? fallback
    }

    static func failures(tasks: [RunnerTask], snapshots: [UUID: RunnerTaskSnapshot],
                         sync: [FileSyncTask], running: Set<UUID>, trust: Set<UUID> = [],
                         watchFailures: [UUID: String] = [:]) -> [WorkspaceEntry] {
        var pending: [WorkspaceEntry] = []
        var syncIssues: [WorkspaceEntry] = []
        for task in sync {
            if trust.contains(task.id) {
                pending.append(WorkspaceEntry(id: .sync(task.id), title: task.name, subtitle: "文件同步 · 待确认服务器身份"))
            } else if let error = task.lastFailure, !running.contains(task.id) {
                let hint = reason(error, fallback: "查看原因")
                syncIssues.append(WorkspaceEntry(id: .sync(task.id), title: task.name, subtitle: "同步失败 · \(hint)"))
            } else if let error = watchFailures[task.id], task.enabled, task.mode == .realtime {
                let hint = reason(error, fallback: "等待重连")
                syncIssues.append(WorkspaceEntry(id: .sync(task.id), title: task.name, subtitle: "监听异常 · \(hint)"))
            }
        }
        return pending + syncIssues + tasks.compactMap { task in
            guard let snapshot = snapshots[task.id], snapshot.state == .failed else { return nil }
            let hint = snapshot.lastExitCode.map { "退出码 \($0)" } ?? "查看日志"
            return WorkspaceEntry(id: .task(task.id), title: task.name, subtitle: "运行失败 · \(hint)")
        }
    }

    static func transfers(_ rows: [FileTransfer]) -> [WorkspaceEntry] {
        rows.compactMap { transfer in
            guard transfer.awaitingConnection || transfer.state == .failed else { return nil }
            let status = transfer.awaitingConnection ? "传输待重连" : "传输失败"
            let hint = transfer.error.map { reason($0, fallback: "") }
            let detail = [status, hint?.isEmpty == false ? hint : nil, transfer.serverName].compactMap { $0 }.joined(separator: " · ")
            return WorkspaceEntry(id: .transfer(transfer.id), title: transfer.filename, subtitle: detail)
        }
    }

    static func distinct(_ items: [WorkspaceEntry]) -> [WorkspaceEntry] {
        var seen = Set<WorkspaceEntry.Target>()
        return items.filter { seen.insert($0.id).inserted }
    }
}

extension WorkspaceSources {
    func isPending(_ target: WorkspaceEntry.Target) -> Bool {
        guard isValid(target) else { return false }
        switch target {
        case .sync(let id):
            guard let task = sync.tasks.first(where: { $0.id == id }) else { return false }
            return sync.isAwaitingTrust(id) || (task.lastFailure != nil && !sync.running.contains(id))
                || (task.enabled && task.mode == .realtime && sync.watchFailuresForReview[id] != nil)
        case .task(let id): return runner.snapshots[id]?.state == .failed
        case .transfer(let id): return remote.transfers.transfers.contains { $0.id == id && ($0.awaitingConnection || $0.state == .failed) }
        case .document(let id): return remote.tabs.contains { $0.editor.documents.contains { $0.id == id && $0.pending && $0.task == nil } }
        case .approval: return true
        default: return false
        }
    }
}

extension EnvironmentValues {
    @Entry var workspaceActivity = WorkspaceActivity()
}

struct WorkspaceActivityItems: PreferenceKey {
    static var defaultValue: [WorkspaceEntry] { [] }
    static func reduce(value: inout [WorkspaceEntry], nextValue: () -> [WorkspaceEntry]) { value += nextValue() }
}

/// Only emit a preference when the visible issues change. Console output and byte counters stay local.
struct WorkspaceActivityMonitor: View {
    @ObservedObject var runner: RunnerStore
    @ObservedObject var sync: FileSyncStore
    @ObservedObject var remote: RemoteFileWorkspace
    let chat: AIChatStore?

    var body: some View {
        let trust = Set(sync.tasks.lazy.map(\.id).filter { sync.isAwaitingTrust($0) })
        let failures = WorkspaceActivity.failures(tasks: runner.tasks, snapshots: runner.snapshots, sync: sync.tasks,
                                                  running: sync.running, trust: trust, watchFailures: sync.watchFailuresForReview)
        let approvals = chat?.sessions.compactMap { session -> WorkspaceEntry? in
            guard let approval = session.approval else { return nil }
            return WorkspaceEntry(id: .approval(approval.id), title: session.info.title,
                                  subtitle: approval.preview == nil ? "AI 对话 · 待确认操作" : "AI 对话 · 待确认分享")
        } ?? []
        ZStack {
            Color.clear.preference(key: WorkspaceActivityItems.self, value: approvals + failures)
            TransferIssues(manager: remote.transfers)
            ForEach(remote.tabs) { tab in EditIssues(editor: tab.editor) }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private struct TransferIssues: View {
        @ObservedObject var manager: TransferManager
        var body: some View {
            Color.clear.preference(key: WorkspaceActivityItems.self, value: WorkspaceActivity.transfers(manager.transfers))
        }
    }

    private struct EditIssues: View {
        @ObservedObject var editor: RemoteFileEditor
        var body: some View {
            let issues = editor.documents.compactMap { document -> WorkspaceEntry? in
                guard document.pending && document.task == nil else { return nil }
                return WorkspaceEntry(id: .document(document.id), title: document.item.name,
                                      subtitle: document.disconnected ? "已断开 · 检查本地副本" : "远程编辑 · 等待回传")
            }
            Color.clear.preference(key: WorkspaceActivityItems.self, value: issues)
        }
    }
}

struct WorkspaceActivityResults {
    enum Source: String, CaseIterable {
        case all = "全部来源", approval = "AI 对话", sync = "文件同步", task = "命令任务"
        case transfer = "文件传输", document = "远程编辑"

        init?(_ target: WorkspaceEntry.Target) {
            switch target {
            case .approval: self = .approval
            case .sync: self = .sync
            case .task: self = .task
            case .transfer: self = .transfer
            case .document: self = .document
            default: return nil
            }
        }
    }

    let rows: [WorkspaceEntry]
    private var counts: [Source: Int] = [:]

    // AppNavigationShell supplies the same ordered, distinct targets to the overview and toolbar.
    init(distinctItems: [WorkspaceEntry], source: Source) {
        counts[.all] = distinctItems.count
        var visible: [WorkspaceEntry] = []
        for item in distinctItems {
            let origin = Source(item.id)
            if let origin { counts[origin, default: 0] += 1 }
            if source == .all || origin == source { visible.append(item) }
        }
        rows = WorkspaceEntry.distinguished(visible)
    }

    func count(_ source: Source) -> Int { counts[source, default: 0] }
}

struct WorkspaceActivityMenu: View {
    let items: [WorkspaceEntry]
    let review: (WorkspaceEntry.Target) -> Void
    var unread: (WorkspaceEntry.Target) -> Bool = { _ in false }
    @Binding var showing: Bool

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: items.isEmpty ? "tray" : "tray.full.fill")
                if !items.isEmpty { Text("\(items.count)").font(.callout.weight(.semibold)).monospacedDigit() }
            }
        }
        .accessibilityIdentifier("workspace.activity")
        .accessibilityLabel("待处理事项，\(items.count) 项").help("待处理事项（\(items.count)）")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            WorkspaceActivityPanel(items: items, unread: unread) { target in
                showing = false
                review(target)
            }
        }
    }
}

private struct WorkspaceActivityPanel: View {
    let items: [WorkspaceEntry]
    var unread: (WorkspaceEntry.Target) -> Bool = { _ in false }
    let review: (WorkspaceEntry.Target) -> Void
    @State private var source = WorkspaceActivityResults.Source.all
    private let rowHeight: CGFloat = 56

    var body: some View {
        let results = WorkspaceActivityResults(distinctItems: items, source: source)
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Text("待处理事项").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("事项来源", selection: $source) {
                    ForEach(WorkspaceActivityResults.Source.allCases, id: \.self) { option in
                        Text("\(option.rawValue)（\(results.count(option))）").tag(option)
                    }
                }.pickerStyle(.menu).labelsHidden().fixedSize().help("按来源筛选待处理事项")
            }.padding(.horizontal, AppTokens.inlineGap)
            if results.rows.isEmpty {
                HStack {
                    Text(source == .all ? "暂无待处理事项" : "此来源暂无待处理事项").foregroundStyle(.secondary)
                    Spacer()
                    if source != .all { Button("查看全部") { source = .all }.buttonStyle(.link) }
                }.padding(.horizontal, AppTokens.inlineGap).frame(height: rowHeight)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(results.rows) { item in row(item) }
                    }
                }
                .frame(height: CGFloat(min(6, results.rows.count)) * rowHeight)
                .id(source)
            }
        }.padding(AppTokens.rowGap).frame(width: 350)
    }

    private func row(_ item: WorkspaceEntry) -> some View {
        let isUnread = unread(item.id)
        return Button { review(item.id) } label: {
            HStack(spacing: AppTokens.rowGap) {
                OverviewToolIcon(item.id.page, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).fontWeight(.medium)
                    Text(item.subtitle).font(.callout).foregroundStyle(.secondary)
                }.lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if isUnread {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.forward").foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(AppTokens.inlineGap).frame(height: rowHeight).contentShape(Rectangle())
        }.buttonStyle(AppCardButtonStyle()).help("\(item.title) · \(item.subtitle)")
            .accessibilityLabel("\(item.title)，\(item.subtitle)\(isUnread ? "，未读" : "")")
    }
}
