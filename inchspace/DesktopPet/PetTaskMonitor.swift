import AppKit
import Combine
import Foundation

@MainActor
final class PetTaskMonitor: PetAlertMonitor {
    private let kind: PetAlertKind
    private unowned let sink: PetAlertSink
    private var observation: AnyCancellable?
    private var sourceBinding: AnyCancellable?
    private var developerMonitor: PetDeveloperMonitor?
    private var watcher: ArchiveFolderWatcher?
    private var work: Task<Void, Never>?
    private var archivePreview: ArchiveWorkspacePreview?
    private var codex: PetCodexEvents?
    private var pendingPaths = Set<String>()

    init(kind: PetAlertKind, sink: PetAlertSink) {
        self.kind = kind
        self.sink = sink
    }

    func start() {
        guard observation == nil, watcher == nil, sourceBinding == nil, developerMonitor == nil else { return }
        switch kind {
        case .servers, .transferProgress, .transferNearEnd, .aiActivity, .aiApproval:
            let sources = PetTaskSources.shared
            sourceBinding = sources.attached.sink { [weak self] in
                guard let self else { return }
                if observation != nil {
                    observation = nil
                    sink.invalidate(kind)
                }
                observation = sources.observe(kind: kind, sink: sink)
            }
            observation = sources.observe(kind: kind, sink: sink)
        case .git, .githubActions, .docker:
            let monitor = PetDeveloperMonitor(kind: kind, sink: sink)
            developerMonitor = monitor
            monitor.start()
        case .xen:
            observation = NotificationCenter.default.publisher(for: XenAlertCenter.didRaiseAlert)
                .sink { [weak self] note in
                    guard let center = note.object as? XenAlertCenter,
                          let event = note.userInfo?["event"] as? XenAlertEvent else { return }
                    self?.show(event, in: center)
                }
        case .autoArchive:
            // Don't bootstrap the archive service from the pet. Recovery or a model
            // run must still originate from the user's configured archive workflow.
            let model = ArchiveViewModel.shared
            observation = model.$isReady.combineLatest(model.$isWatching, model.$state.map(\.configuration))
                .removeDuplicates { $0 == $1 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.watchWorkspace(model) }
        case .codex:
            let home = AppEnvironmentStore.shared.environment()["CODEX_HOME"]
            let root = PetCodexEvents.sessionsDirectory(home: home)
            let events = PetCodexEvents(root: root, since: Date())
            codex = events
            watcher = ArchiveFolderWatcher(changedPaths: { [weak self] in self?.readCodex($0, events: events) })
            if watcher?.start(url: root, latency: 1) != true || !FileManager.default.isReadableFile(atPath: root.path) {
                sink.status(kind, "暂时找不到可读取的本机 Codex 会话。")
            }
        default: break
        }
    }

    func stop() {
        observation = nil
        sourceBinding = nil
        developerMonitor?.stop()
        developerMonitor = nil
        watcher?.stop()
        watcher = nil
        work?.cancel()
        work = nil
        codex = nil
        pendingPaths.removeAll()
        archivePreview = nil
    }

    isolated deinit { stop() }

    private func show(_ event: XenAlertEvent, in center: XenAlertCenter) {
        let valid: @MainActor () -> Bool = { [weak center] in
            center?.events.contains { $0.id == event.id && !$0.acknowledged && $0.recoveredAt == nil } == true
        }
        sink.post(PetAlert(
            kind: .xen, title: "Xen 资源告警", detail: event.title, mood: .busy,
            actions: [
                PetAlertAction("查看详情") { [weak self, weak center] in
                    self?.sink.open(.servers) {
                        if valid() { center?.requestedHistoryEvent = event.id }
                    }
                },
                PetAlertAction("确认告警") { [weak center] in
                    guard let center, valid() else { return }
                    center.acknowledge(event)
                    if valid() { throw SystemToolError(message: "未能保存告警确认，请在 Xen 中重试。") }
                }
            ], isValid: valid
        ))
    }

    private func watchWorkspace(_ model: ArchiveViewModel) {
        watcher?.stop()
        watcher = nil
        work?.cancel()
        archivePreview = nil
        guard model.isReady, model.hasArchiveConsent, let scope = model.workspaceScope,
              let bookmark = model.workspace?.bookmark else {
            sink.status(kind, "请先在「自动归档」载入并授权整理目录。")
            return
        }
        sink.status(kind, nil)
        // The archive's own watcher already runs the planner. Avoid a second pass.
        guard !model.isWatching else { return }
        watcher = ArchiveFolderWatcher { [weak self] in self?.preview(model, scope: scope) }
        guard let url = try? SecurityScopedBookmarkService.resolve(bookmark), watcher?.start(url: url) == true else {
            sink.status(kind, "无法监视整理目录，请在「自动归档」重新授权。")
            return
        }
        preview(model, scope: scope)
    }

    private func preview(_ model: ArchiveViewModel, scope: ArchiveWorkspaceScope) {
        guard observation != nil, !model.isWatching, model.canInspectWorkspace else { return }
        work?.cancel()
        work = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
                let result = try await model.previewWorkspace(scope)
                guard let self, !Task.isCancelled, model.workspaceScope == scope, !model.isWatching else { return }
                sink.status(kind, nil)
                guard archivePreview != result else { return }
                archivePreview = result
                guard result.newOrChanged > 0 else { return }
                let revision = model.workspaceRevision
                let valid: @MainActor () -> Bool = { [weak self] in
                    self?.archivePreview == result && model.workspaceRevision == revision && model.workspaceScope == scope
                        && model.canInspectWorkspace && model.hasArchiveConsent && !model.isWatching
                }
                sink.post(PetAlert(
                    kind: .autoArchive, title: "有文件可整理", detail: "发现 \(result.newOrChanged) 个新增或有变动的文件。",
                    actions: [
                        PetAlertAction("查看方案…") {
                            guard valid() else { return }
                            try await model.reviewArchivePlan(result, scope: scope, revision: revision)
                        },
                        PetAlertAction("打开归档") { [weak self] in self?.sink.open(.autoArchive) }
                    ], isValid: valid
                ))
            } catch {
                if !Task.isCancelled { self?.sink.status(.autoArchive, "无法预览整理目录，请检查工作区授权。") }
            }
        }
    }

    private func readCodex(_ paths: [String], events: PetCodexEvents) {
        guard codex === events else { return }
        pendingPaths.formUnion(paths.filter { $0.hasSuffix(".jsonl") })
        guard !pendingPaths.isEmpty, work == nil else { return }
        work = Task { [weak self] in
            while let self, let path = pendingPaths.popFirst() {
                let completed = await events.completed(in: URL(fileURLWithPath: path))
                guard !Task.isCancelled, codex === events else { return }
                for thread in completed {
                    sink.status(.codex, nil)
                    sink.post(PetAlert(
                        kind: .codex, title: "Codex 任务已完成", detail: "可以回到本机对话查看结果。", mood: .success,
                        actions: [
                            PetAlertAction("查看对话") { [weak self] in
                                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex"),
                                   let url = URL(string: "codex://threads/\(thread.uuidString.lowercased())") {
                                    _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
                                } else { self?.sink.open(.codexChats) }
                            },
                            PetAlertAction("复制对话 ID") { [weak self] in self?.sink.copy(thread.uuidString.lowercased()) }
                        ]
                    ))
                }
            }
            self?.work = nil
        }
    }
}

extension ArchiveViewModel {
    fileprivate func reviewArchivePlan(_ plan: ArchiveWorkspacePreview, scope: ArchiveWorkspaceScope, revision: UUID) async throws {
        let provider = archiveProvider
        let disclosure = archiveModelDisclosure
        let alert = NSAlert()
        alert.messageText = "整理目录预览"
        var lines = ["整理目录 · \(workspace?.url.path ?? "")",
                     "已扫描 \(plan.scanned) 个文件，其中 \(plan.newOrChanged) 个新增或有变动，另有 \(plan.unresolved) 个可能复核。"]
        if plan.partial { lines.append("部分文件未扫描，以下仅为已扫描部分。") }
        let examples = plan.sampleNames.map { String($0.replacing(#/\s+/#, with: " ").prefix(80)) }
        lines.append(examples.joined(separator: "\n"))
        if let disclosure {
            lines += [disclosure, Self.dataNotice, Self.changesNotice]
            alert.addButton(withTitle: "整理一次")
        } else {
            lines.append("请先在设置中配置默认模型。")
            alert.addButton(withTitle: "模型设置")
        }
        alert.addButton(withTitle: "取消")
        alert.informativeText = lines.joined(separator: "\n\n")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard disclosure != nil else { openModelSettings(); return }
        guard try await previewWorkspace(scope) == plan, workspaceRevision == revision, !isWatching,
              PetAlertSink.shared.isEnabled(.autoArchive),
              archiveProvider == provider, archiveModelDisclosure == disclosure else {
            throw ArchiveError("待整理文件或设置已变化，请在「自动归档」重新核对。")
        }
        try organizeOnce(scope)
    }

    func notifyArchiveEnded(summary: ArchiveRunSummary?) {
        guard PetAlertSink.shared.isEnabled(.autoArchive), let folder = workspace else { return }
        let detail = summary.map {
            "移动 \($0.movedFiles) 个文件，改名 \($0.renamedFiles) 个，调整 \($0.movedDirectories + $0.createdDirectories + $0.removedDirectories) 个目录。"
        } ?? "打开自动归档查看原因。"
        PetAlertSink.shared.post(PetAlert(
            kind: .autoArchive, title: summary == nil ? "自动归档失败" : "自动归档完成", detail: detail,
            mood: summary == nil ? .failure : .success,
            actions: [
                PetAlertAction("查看记录") { PetAlertSink.shared.open(.autoArchive) },
                PetAlertAction("在访达中显示") { [weak self] in self?.reveal(folder.url) }
            ], isValid: { [weak self] in self?.workspace == folder }
        ))
    }
}
