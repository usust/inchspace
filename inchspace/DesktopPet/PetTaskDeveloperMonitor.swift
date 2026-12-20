import AppKit
import Foundation

@MainActor
final class PetDeveloperMonitor: PetAlertMonitor {
    typealias Reader = @Sendable (PetDeveloperTarget) async throws -> PetDeveloperSample
    private let kind: PetAlertKind
    private unowned let sink: PetAlertSink
    private let reader: Reader
    private var polling: Task<Void, Never>?
    private var changedProject: UUID?
    private var container: PetContainerState?
    private var completed: [String] = []
    private var pending: Set<String>?
    private var started = Date()

    init(kind: PetAlertKind, sink: PetAlertSink, reader: @escaping Reader = PetDeveloperCLI.read) {
        self.kind = kind
        self.sink = sink
        self.reader = reader
    }

    func start() {
        guard polling == nil, sink.isEnabled(kind) else { return }
        guard let target = PetDeveloperTarget.load(kind, defaults: sink.defaults) else {
            let hint = switch kind {
            case .git: "请选择一个本机 Git 项目。"
            case .docker: "请保存一个本机容器名称。"
            default: "请保存一个 GitHub 仓库名称。"
            }
            sink.status(kind, hint)
            return
        }
        started = .now
        polling = Task { [weak self, reader] in
            while !Task.isCancelled {
                do {
                    let result = try await reader(target)
                    guard !Task.isCancelled else { return }
                    self?.accept(result, target: target)
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    sink.status(kind, target.errorHint)
                }
                do { try await Task.sleep(for: target.interval) } catch { return }
            }
        }
    }

    func stop() {
        polling?.cancel()
        polling = nil
        changedProject = nil
        container = nil
        pending = nil
        completed.removeAll()
    }

    isolated deinit { stop() }

    func accept(_ sample: PetDeveloperSample, target: PetDeveloperTarget) {
        guard sink.isEnabled(kind), PetDeveloperTarget.load(kind, defaults: sink.defaults) == target else { return }
        sink.status(kind, nil)
        switch (target, sample) {
        case (.git, .git(let project, let changed)):
            guard changed != (changedProject != nil) else { return }
            changedProject = changed ? UUID() : nil
            sink.pruneInvalid()
            guard let changedProject else { return }
            sink.post(PetAlert(kind: .git, title: "Git 有未提交的修改", detail: project.lastPathComponent,
                               actions: [PetAlertAction("打开项目") {
                guard NSWorkspace.shared.open(project) else { throw CocoaError(.fileReadUnknown) }
            }, PetAlertAction("打开终端") { [weak sink] in sink?.openTerminal(in: project) }],
                               isValid: { [weak self] in self?.changedProject == changedProject }))
        case (.docker(let name), .docker(let state)):
            let prior = container
            container = state
            guard prior != state else { return }
            sink.pruneInvalid()
            // Initial inspection is a baseline. Do not replay a past crash on every launch.
            guard prior != nil, state.failed else { return }
            let reason = state.oom ? "内存不足" : "退出码 \(state.code)"
            var actions = [PetAlertAction("复制名称") { [weak sink] in sink?.copy(name) }]
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.docker.docker") {
                actions.insert(PetAlertAction("打开 Docker") {
                    guard NSWorkspace.shared.open(app) else { throw CocoaError(.fileReadUnknown) }
                }, at: 0)
            }
            sink.post(PetAlert(kind: .docker, title: "Docker 容器异常停止", detail: "\(name) · \(reason)", mood: .failure,
                               actions: actions, isValid: { [weak self] in self?.container == state }))
        case (.actions(let repository), .actions(let runs)):
            let previouslyPending = pending
            pending = Set(runs.filter { !$0.completed }.map(\.key))
            // The list may briefly omit a run or change page order. Keep a bounded history of attempts.
            for run in runs where run.completed && !completed.contains(run.key) {
                completed.append(run.key)
                if completed.count > 200 { completed.removeFirst() }
                guard let previouslyPending, run.updatedAt >= started || previouslyPending.contains(run.key) else { continue }
                guard let url = URL(string: "https://github.com/\(repository)/actions/runs/\(run.databaseId)/attempts/\(run.attempt)") else { continue }
                let mood: PetMood = switch run.conclusion { case "success": .success; case "failure", "timed_out": .failure; default: .normal }
                sink.post(PetAlert(kind: .githubActions, title: "GitHub Actions \(run.result)", detail: "\(repository) · #\(run.databaseId)", mood: mood,
                                   actions: [PetAlertAction("查看运行") {
                    guard NSWorkspace.shared.open(url) else { throw CocoaError(.fileReadUnknown) }
                }]))
            }
        default: break
        }
    }
}
