import Foundation

/// A saved name selects a dependency. Ownership applies only to a particular running instance.
struct ProjectDockerUse: Equatable, Identifiable {
    let id: String
    let name: String
    let startedAt: String
    let managed: Bool

    func matches(_ container: ProjectDockerContainer) -> Bool {
        id == container.id && name == container.name && startedAt == container.startedAt
    }
}

struct ProjectStopPlan: Identifiable, Equatable {
    struct Container: Identifiable, Equatable {
        let use: ProjectDockerUse
        let shared: Bool
        var id: String { use.id }
        var willStop: Bool { use.managed && !shared }
        var explanation: String {
            if !use.managed { return "原本就在运行，保留" }
            return shared ? "其他项目仍在使用，保留" : "核对运行实例后停止"
        }
    }

    let project: WorkspaceProject
    let runs: [ProjectCommandRun]
    let containers: [Container]
    var id: UUID { project.id }
}

/// ProjectStore serializes changes across projects. Runtime ownership never goes into projects.json.
@MainActor
final class ProjectDockerManager {
    let client: any ProjectDockerClient
    private let readinessTimeout: Duration
    private var sessions: [UUID: [ProjectDockerUse]] = [:]

    init(client: any ProjectDockerClient, readinessTimeout: Duration) {
        self.client = client
        self.readinessTimeout = readinessTimeout
    }

    var projectIDs: [UUID] { Array(sessions.keys) }
    var hasManagedContainers: Bool { sessions.values.contains { $0.contains(where: \.managed) } }
    func hasSession(_ projectID: UUID) -> Bool { sessions[projectID] != nil }

    func stopPlan(for projectID: UUID) -> [ProjectStopPlan.Container] {
        (sessions[projectID] ?? []).reversed().map { use in
            let shared = sessions.contains { $0.key != projectID && $0.value.contains(use) }
            return .init(use: use, shared: shared)
        }
    }

    func prepare(_ project: WorkspaceProject, check: () throws -> Void, progress: (String) -> Void) async throws {
        let names = project.dockerContainers
        guard !names.isEmpty else { return }
        progress("正在检查本机 Docker 容器…")
        // Resolve the complete set before starting any of it. Recheck each full ID before use.
        let available = try await client.list()
        try check()
        let byName = Dictionary(available.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let targets = try names.map { name in
            guard let target = byName[name] else { throw missing(name) }
            try validate(target)
            return target
        }
        for (index, target) in targets.enumerated() {
            try check()
            progress("正在准备容器 \(index + 1)/\(targets.count) · \(target.name)")
            var current = try await inspect(target.id, name: target.name)
            try validate(current)
            try check()
            let needsStart = current.state != "running"
            if needsStart {
                // A cancelled UI task must still learn which instance Docker started before cleanup.
                current = try await Task { try await start(target) }.value
            }
            let managed = needsStart || sessions.values.contains { uses in
                uses.contains { $0.managed && $0.matches(current) }
            }
            sessions[project.id, default: []].append(.init(id: current.id, name: current.name,
                                                          startedAt: current.startedAt, managed: managed))
        }
        try await waitUntilReady(project.id, check: check, progress: progress)
    }

    private func validate(_ container: ProjectDockerContainer) throws {
        if container.autoRemove && container.state != "running" {
            throw Failure("容器“\(container.name)”会在退出后自动删除。请改用未启用 --rm 的容器。")
        }
        switch container.state {
        case "created", "exited", "running": break
        case "paused": throw Failure("容器“\(container.name)”已暂停。请先在 Docker 中恢复运行。")
        default: throw Failure("容器“\(container.name)”当前无法启动。请在 Docker 中检查状态。")
        }
    }

    private func start(_ target: ProjectDockerContainer) async throws -> ProjectDockerContainer {
        do { try await client.start(target.id) }
        catch { throw Failure("容器“\(target.name)”启动失败。\(error.localizedDescription)") }
        do { return try await inspect(target.id, name: target.name) }
        catch {
            // Docker may briefly disconnect just after acknowledging a start.
            if let current = try? await inspect(target.id, name: target.name) { return current }
            throw Failure("容器“\(target.name)”已请求启动，但无法核对运行实例。请在 Docker 中手动检查。")
        }
    }

    private func inspect(_ id: String, name: String) async throws -> ProjectDockerContainer {
        guard let current = try await client.inspect(id), current.id == id, current.name == name else { throw missing(name) }
        return current
    }

    private func missing(_ name: String) -> Failure {
        Failure("未找到原来的容器“\(name)”。请在项目设置中刷新并重新选择。")
    }

    private func waitUntilReady(_ projectID: UUID, check: () throws -> Void, progress: (String) -> Void) async throws {
        let deadline = ContinuousClock.now + readinessTimeout
        while true {
            var pending: [String] = []
            for use in sessions[projectID] ?? [] {
                try check()
                let current = try await inspect(use.id, name: use.name)
                guard use.matches(current), current.state == "running" else {
                    throw Failure("容器“\(use.name)”已停止或运行实例已变更。请检查容器日志后重试。")
                }
                switch current.health {
                case nil, "healthy": break
                case "starting": pending.append(use.name)
                default: throw Failure("容器“\(use.name)”未通过健康检查。请检查容器日志后重试。")
                }
            }
            guard !pending.isEmpty else { return }
            let names = pending.joined(separator: "、")
            guard ContinuousClock.now < deadline else { throw Failure("等待容器健康检查超时。请检查 \(names) 后重试。") }
            progress("正在等待容器健康检查 · \(names)")
            try await Task.sleep(until: min(.now + .milliseconds(500), deadline), clock: .continuous)
        }
    }

    struct Release {
        var stopped = 0
        var changed: [String] = []
        var failed: [String] = []

        var message: String {
            var lines: [String] = []
            if stopped > 0 { lines.append("已停止 \(stopped) 个容器。") }
            if !changed.isEmpty { lines.append("容器实例已变更，已保留 \(changed.joined(separator: "、"))。") }
            if !failed.isEmpty { lines.append("未能停止 \(failed.joined(separator: "、"))。请检查 Docker 后重试「停止项目」。") }
            return lines.joined()
        }
    }

    func release(_ projectID: UUID, progress: (String) -> Void) async -> Release {
        var result = Release()
        for entry in stopPlan(for: projectID) where entry.willStop {
            let use = entry.use
            guard !Task.isCancelled else { result.failed.append(use.name); continue }
            progress("正在停止容器 · \(use.name)")
            do {
                guard let current = try await client.inspect(use.id), !["created", "exited", "dead"].contains(current.state) else { continue }
                guard use.matches(current), !current.autoRemove else { result.changed.append(use.name); continue }
                try Task.checkCancellation()
                try await client.stop(use.id)
                result.stopped += 1
            } catch { result.failed.append(use.name) }
        }
        if result.failed.isEmpty { sessions[projectID] = nil }
        else { sessions[projectID]?.removeAll { !result.failed.contains($0.name) } }
        return result
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
