import Combine
import Foundation

/// A durable, privacy-minimised queue of unresolved work.
///
/// Records carry only stable, local object references and application-owned summaries. Titles,
/// paths, commands, logs, messages and other user content must never be stored here.
nonisolated struct FeatureOutputRecord: Codable, Identifiable, Equatable {
    enum Origin: String, Codable {
        case workspaceActivity
    }

    enum Kind: String, Codable {
        case approval
        case blocker
        case failure
    }

    let id: UUID
    let target: WorkspaceEntry.Target
    let origin: Origin
    var kind: Kind
    var title: String
    var detail: String
    let createdAt: Date
    var updatedAt: Date
    var readAt: Date?
    var resolvedAt: Date?

    var isOpen: Bool { resolvedAt == nil }
}

/// Persists actionable work so quiet mode, a hidden pet or a page change cannot erase it.
///
/// The store deliberately has no callback or action closure. Consumers must resolve the target
/// again through the owning feature before performing a side effect.
@MainActor
final class FeatureOutputInbox: ObservableObject {
    static let shared = FeatureOutputInbox()

    private nonisolated static let storageKey = "featureOutput.inbox.v1"
    private static let maximumRecords = 100

    @Published private(set) var records: [FeatureOutputRecord]

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = FeatureOutputInbox.storageKey) {
        self.defaults = defaults
        self.key = key
        records = Self.load(from: defaults, key: key)
    }

    /// Reconciles durable work with the live workspace activity projection.
    ///
    /// A source that is no longer represented by the live projection has resolved. Only generic
    /// templates are persisted; caller-supplied task names and subtitles are intentionally ignored.
    func reconcileWorkspace(_ entries: [WorkspaceEntry], now: Date = .now) {
        var liveOrder: [(target: WorkspaceEntry.Target, descriptor: SafeDescriptor)] = []
        var live: [WorkspaceEntry.Target: SafeDescriptor] = [:]
        for entry in entries {
            guard live[entry.id] == nil, let descriptor = Self.safeDescriptor(for: entry.id) else { continue }
            live[entry.id] = descriptor
            liveOrder.append((entry.id, descriptor))
        }
        var changed = false

        for index in records.indices where records[index].origin == .workspaceActivity && records[index].isOpen {
            if let descriptor = live[records[index].target] {
                if records[index].kind != descriptor.kind || records[index].title != descriptor.title
                    || records[index].detail != descriptor.detail {
                    records[index].kind = descriptor.kind
                    records[index].title = descriptor.title
                    records[index].detail = descriptor.detail
                    records[index].updatedAt = now
                    changed = true
                }
            } else {
                records[index].resolvedAt = now
                records[index].updatedAt = now
                changed = true
            }
        }

        var openCount = records.filter { $0.origin == .workspaceActivity && $0.isOpen }.count
        for (target, descriptor) in liveOrder {
            guard openCount < Self.maximumRecords,
                  !records.contains(where: { $0.origin == .workspaceActivity && $0.target == target && $0.isOpen })
            else { continue }
            records.append(FeatureOutputRecord(
                id: UUID(),
                target: target,
                origin: .workspaceActivity,
                kind: descriptor.kind,
                title: descriptor.title,
                detail: descriptor.detail,
                createdAt: now,
                updatedAt: now,
                readAt: nil,
                resolvedAt: nil
            ))
            openCount += 1
            changed = true
        }

        if changed {
            prune(now: now)
            save()
        }
    }

    /// Rows suitable for the shared activity panel. The local target resolves the destination.
    var workspaceEntries: [WorkspaceEntry] {
        records
            .filter { $0.origin == .workspaceActivity && $0.isOpen }
            .sorted { $0.createdAt > $1.createdAt }
            .map { WorkspaceEntry(id: $0.target, title: $0.title, subtitle: $0.detail) }
    }

    func containsOpen(_ target: WorkspaceEntry.Target) -> Bool {
        records.contains { $0.isOpen && $0.target == target }
    }

    func isUnread(_ target: WorkspaceEntry.Target) -> Bool {
        records.contains { $0.isOpen && $0.target == target && $0.readAt == nil }
    }

    func markRead(_ target: WorkspaceEntry.Target, at date: Date = .now) {
        let indices = records.indices.filter { records[$0].isOpen && records[$0].target == target }
        guard indices.contains(where: { records[$0].readAt == nil }) else { return }
        for index in indices where records[index].readAt == nil {
            records[index].readAt = date
            records[index].updatedAt = date
        }
        save()
    }

    /// Explicit acknowledgement is separate from source resolution; callers choose whether a
    /// user actually handled the item before resolving it.
    func resolve(_ target: WorkspaceEntry.Target, at date: Date = .now) {
        let indices = records.indices.filter { records[$0].isOpen && records[$0].target == target }
        guard !indices.isEmpty else { return }
        for index in indices {
            records[index].resolvedAt = date
            records[index].updatedAt = date
        }
        save()
    }

    func clearResolved(now: Date = .now) {
        let oldCount = records.count
        prune(now: now)
        if records.count != oldCount { save() }
    }

    private func prune(now: Date) {
        records.removeAll { record in
            guard let resolvedAt = record.resolvedAt else { return false }
            return now.timeIntervalSince(resolvedAt) > 7 * 24 * 60 * 60
        }
        if records.count > Self.maximumRecords {
            let ordered = records.sorted { left, right in
                if left.isOpen != right.isOpen { return !left.isOpen }
                return left.updatedAt < right.updatedAt
            }
            let removed = Set(ordered.prefix(records.count - Self.maximumRecords).map(\.id))
            records.removeAll { removed.contains($0.id) }
        }
        records.sort { $0.updatedAt > $1.updatedAt }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: key)
    }

    private static func load(from defaults: UserDefaults, key: String) -> [FeatureOutputRecord] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([FeatureOutputRecord].self, from: data) else {
            return []
        }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        let current = decoded.filter { record in
            guard let resolvedAt = record.resolvedAt else { return true }
            return resolvedAt > cutoff
        }
        return Array(current.sorted { $0.updatedAt > $1.updatedAt }.prefix(maximumRecords))
    }

    private typealias SafeDescriptor = (kind: FeatureOutputRecord.Kind, title: String, detail: String)

    private static func safeDescriptor(
        for target: WorkspaceEntry.Target
    ) -> SafeDescriptor? {
        switch target {
        case .approval:
            return (.approval, "AI 对话待确认", "有操作或结果等待确认")
        case .task:
            return (.failure, "命令任务需要处理", "任务运行失败，打开查看原因")
        case .sync:
            return (.blocker, "文件同步需要处理", "同步、主机身份或实时监听需要核对")
        case .transfer:
            return (.failure, "文件传输需要处理", "传输失败或等待重新连接")
        case .document:
            return (.blocker, "远程编辑等待回传", "有本地修改尚未回传")
        default:
            return nil
        }
    }
}
