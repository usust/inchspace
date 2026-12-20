import AppKit
import Foundation

// Keep commands, logs and model responses inside the original tool. Each action
// targets the operation that produced the notification, even after navigation.
extension RunnerStore {
    func notifyServiceEnded(_ service: RunnerService, on server: RunnerServer? = nil, action: RunnerServiceAction,
                            attempt: UUID, failed: Bool, sink: PetAlertSink) {
        guard sink.isEnabled(.runner), !Task.isCancelled else { return }
        let id = service.id
        let key = server.map { "\($0.id):\(id)" } ?? id
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self, self.serviceAttempts[key] == attempt else { return false }
            if let server { return self.servers.contains(server) }
            return self.localServices.contains { $0.id == id } || self.managedLocalServices.contains { $0.id == id }
        }
        let verb: String = switch action { case .start: "启动"; case .stop: "停止"; case .restart: "重启" }
        let title = "\(server == nil ? "本机" : "远程")服务\(verb)\(failed ? "失败" : "成功")"
        let name = service.serviceName
        var actions = [PetAlertAction(server == nil ? "查看服务" : "查看结果") { [weak self, weak sink] in
            sink?.open(.runner) {
                guard let self, valid() else { return }
                if let server {
                    // Show only the existing snapshot. Fetching remote logs would start a new SSH session.
                    let cached = self.remoteServices[server.id]?.first { $0.id == id }
                    self.requestedServiceLog = ServiceLogPresentation(title: name, text: [
                        "服务器 · \(server.name)", "服务 · \(name)", title, "最近记录的状态 · \(cached?.state.title ?? "未知")"
                    ].joined(separator: "\n"))
                } else { self.requestedLocalServiceID = id }
            }
        }]
        if server == nil {
            actions.append(PetAlertAction("查看日志") { [weak self, weak sink] in
                sink?.open(.runner) {
                    Task { @MainActor in
                        guard let self, valid(), let current = self.localServices.first(where: { $0.id == id }) else { return }
                        let text = await self.localServiceLogs(current)
                        guard valid(), sink?.isEnabled(.runner) == true else { return }
                        self.requestedServiceLog = ServiceLogPresentation(title: "\(name) 日志", text: text)
                    }
                }
            })
        }
        sink.post(PetAlert(kind: .runner, title: title, detail: name, mood: failed ? .failure : .success,
                           actions: actions, isValid: valid))
    }

    func notifyTaskStarted(_ task: RunnerTask) {
        guard PetAlertSink.shared.isEnabled(.runner), let startedAt = snapshots[task.id]?.startedAt else { return }
        Task { [weak self] in
            // Give the task time to print its local URL. Quick jobs get only a result bubble.
            try? await Task.sleep(for: .seconds(2))
            guard let self, isCurrentRun(task, startedAt: startedAt, state: .running) else { return }
            if PetAlertSink.shared.isEnabled(.serviceReady), snapshots[task.id]?.detectedWebURL != nil { return }
            var actions: [PetAlertAction] = []
            if let url = snapshots[task.id]?.webURL(for: task) {
                actions.append(PetAlertAction("打开网页") { [weak self] in
                    guard self?.isCurrentRun(task, startedAt: startedAt, state: .running) == true,
                          self?.snapshots[task.id]?.webURL(for: task) == url else { return }
                    NSWorkspace.shared.open(url)
                })
            }
            actions.append(logAction(task.id, sink: .shared))
            actions.append(PetAlertAction("停止", destructive: true) { [weak self] in
                guard self?.isCurrentRun(task, startedAt: startedAt, state: .running) == true else { return }
                self?.stop(task.id)
            })
            PetAlertSink.shared.post(PetAlert(
                kind: .runner, title: "任务已启动", detail: task.name, mood: .busy, actions: actions,
                isValid: { [weak self] in
                    guard let self, self.isCurrentRun(task, startedAt: startedAt, state: .running) else { return false }
                    return !PetAlertSink.shared.isEnabled(.serviceReady) || self.snapshots[task.id]?.detectedWebURL == nil
                }
            ))
        }
    }

    func notifyTaskEnded(_ task: RunnerTask, failed: Bool, busyPort: Int? = nil, sink: PetAlertSink) {
        let conflict = failed && busyPort != nil && sink.isEnabled(.portConflict)
        let installed = !failed && sink.isEnabled(.dependencyInstall) && PetDeveloperSignals.isDependencyInstall(task.command)
        guard sink.isEnabled(.runner) || conflict || installed else { return }
        let state: RunnerTaskState = failed ? .failed : .stopped
        let startedAt = snapshots[task.id]?.startedAt
        let valid: @MainActor () -> Bool = { [weak self] in
            self?.isCurrentRun(task, startedAt: startedAt, state: state) == true
        }
        var actions = [logAction(task.id, sink: sink)]
        if conflict, let busyPort {
            actions.insert(PetAlertAction("查看端口") { [weak sink] in
                sink?.open(.portManager) {
                    if valid() { PetPortSelection.shared.port = busyPort }
                }
            }, at: 0)
        }
        if sink.isEnabled(.runner), !conflict {
            actions.append(PetAlertAction("重新运行") { [weak self, weak sink] in
                guard valid(), sink?.isEnabled(.runner) == true else { return }
                try self?.startApproved(task.id)
            })
        }
        let title: String
        if conflict, let busyPort { title = "端口 \(busyPort) 已被占用" }
        else if installed { title = "项目依赖安装完成" }
        else { title = failed ? "任务运行失败" : "任务运行完成" }
        sink.post(PetAlert(kind: conflict ? .portConflict : installed ? .dependencyInstall : .runner,
                           title: title, detail: task.name, mood: failed ? .failure : .success,
                           actions: actions, isValid: valid))
    }

    func isCurrentRun(_ task: RunnerTask, startedAt: Date?, state: RunnerTaskState) -> Bool {
        guard let snapshot = snapshots[task.id], snapshot.startedAt == startedAt, snapshot.state == state,
              !isStopping(task.id) else { return false }
        guard var current = tasks.first(where: { $0.id == task.id }) else { return false }
        // Presentation-only changes do not invalidate the identity of a running job.
        current.groupID = task.groupID
        current.isFavorite = task.isFavorite
        return current == task
    }

    func logAction(_ id: UUID, sink: PetAlertSink) -> PetAlertAction {
        PetAlertAction("查看日志") { [weak self, weak sink] in
            sink?.open(.runner) {
                if self?.tasks.contains(where: { $0.id == id }) == true { self?.requestedLogTaskID = id }
            }
        }
    }
}

extension AIChatStore {
    func notifyReplyReady(in chat: AIChatSession, sink: PetAlertSink) {
        guard sink.isEnabled(.aiChat) else { return }
        let updatedAt = chat.info.updatedAt
        sink.post(PetAlert(
            kind: .aiChat, title: "AI 已回复", detail: "回答已生成，可以回到对话查看。", mood: .success,
            actions: [PetAlertAction("查看回答") { [weak self, weak chat, weak sink] in
                sink?.open(.aiChat) {
                    guard let self, let chat, self.sessions.contains(where: { $0 === chat }),
                          chat.info.updatedAt == updatedAt, !chat.info.isGenerating else { return }
                    self.select(chat)
                }
            }], isValid: { [weak self, weak chat] in
                guard let chat, chat.info.updatedAt == updatedAt, !chat.info.isGenerating else { return false }
                return self?.sessions.contains(where: { $0 === chat }) == true
            }
        ))
    }
}

extension FileSyncStore {
    /// Read rsync's itemized changes, not the summary text it prints even for an empty sync.
    static func hasSyncChanges(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            if line.hasPrefix("*deleting ") || line.hasPrefix("deleting ") { return true }
            guard let match = line.firstMatch(of: #/^([<>ch.])[fdLDS]([cstTpoguax+?. ]{7,9})\s/#) else { return false }
            return match.1 != "." || match.2.contains(where: { $0 != "." && $0 != " " })
        }
    }

    func notifySyncEnded(_ id: UUID, succeeded: Bool, recovered: Bool = false, sink: PetAlertSink) {
        guard sink.isEnabled(.fileSync), let task = tasks.first(where: { $0.id == id }) else { return }
        let lastAttempt = task.lastAttempt
        let bookmark = task.localBookmark
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let current = self?.tasks.first(where: { $0.id == id }) else { return false }
            return current.lastAttempt == lastAttempt && current.localBookmark == bookmark
        }
        let trust = isAwaitingTrust(id)
        var actions = [PetAlertAction(trust ? "核对主机" : "查看详情") { [weak self, weak sink] in
            sink?.open(.fileSync) {
                if valid() { self?.requestedReview = ReviewRequest(id: id, retry: false) }
            }
        }]
        if succeeded, let bookmark {
            actions.append(PetAlertAction("打开目录") {
                guard valid() else { return }
                let folder = try SecurityScopedBookmarkService.resolve(bookmark)
                let access = folder.startAccessingSecurityScopedResource()
                defer { if access { folder.stopAccessingSecurityScopedResource() } }
                NSWorkspace.shared.open(folder)
            })
        } else if !trust {
            actions.append(PetAlertAction("重试…") { [weak self, weak sink] in
                guard valid() else { return }
                // Use the sync page's confirmation and host-key review before any transfer.
                sink?.open(.fileSync) {
                    if valid() { self?.requestedReview = ReviewRequest(id: id, retry: true) }
                }
            })
        }
        sink.post(PetAlert(
            kind: .fileSync, title: recovered ? "文件同步已恢复" : succeeded ? "文件同步完成" : "文件同步失败", detail: task.name,
            mood: succeeded ? .success : .failure, actions: actions, isValid: valid
        ))
    }
}

extension RemoteFileViewModel {
    func notifyTransferEnded(_ transfer: FileTransfer) {
        guard PetAlertSink.shared.isEnabled(.remoteFiles), let generation = transfer.connectionGeneration,
              generation == connectionGeneration else { return }
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self, self.connectionGeneration == generation else { return false }
            return self.transfers.transfers.contains { $0.attemptID == transfer.attemptID && $0.state == transfer.state }
        }
        let destination = transfer.destination
        let name = (destination as NSString).lastPathComponent
        let succeeded = transfer.state == .completed
        var actions: [PetAlertAction] = []
        if succeeded, transfer.direction == .download {
            actions.append(PetAlertAction("在访达中显示") {
                guard FileManager.default.fileExists(atPath: destination) else { throw CocoaError(.fileNoSuchFile) }
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: destination)])
            })
        } else if succeeded {
            actions.append(PetAlertAction("定位文件") { [weak self] in
                PetAlertSink.shared.open(.remoteFiles) {
                    Task { @MainActor in
                        guard let self, valid() else { return }
                        self.workspace?.select(self)
                        let parent = (destination as NSString).deletingLastPathComponent
                        await self.navigateRemote(to: parent)
                        guard valid(), self.remotePath == parent else { return }
                        guard let item = self.remoteItems.first(where: { $0.path == destination }) else {
                            self.presentedError = ServerPresentedError("未找到目标文件，请检查隐藏文件选项或刷新目录。")
                            return
                        }
                        self.selectedRemoteIDs = [item.id]
                        self.requestedRemoteFile = item.id
                    }
                }
            })
        }
        actions.append(PetAlertAction("查看传输") { [weak self] in
            PetAlertSink.shared.open(.remoteFiles) {
                guard let self, valid() else { return }
                self.workspace?.select(self)
                self.showsTransfers = true
            }
        })
        let direction = transfer.direction == .download ? "下载" : "上传"
        PetAlertSink.shared.post(PetAlert(
            kind: .remoteFiles, title: "文件\(direction)\(succeeded ? "完成" : "失败")", detail: name,
            mood: succeeded ? .success : .failure, actions: actions, isValid: valid
        ))
    }
}

extension ServerManager {
    func notifyServerOffline(_ server: Server) {
        guard PetAlertSink.shared.isEnabled(.servers) else { return }
        let id = server.id
        PetAlertSink.shared.post(PetAlert(
            kind: .servers, title: "服务器已离线", detail: server.name, mood: .offline,
            actions: [
                PetAlertAction("查看详情") { [weak self] in
                    PetAlertSink.shared.open(.servers) {
                        if self?.servers.contains(server) == true { self?.requestedServerReview = id }
                    }
                },
                PetAlertAction("重新检测") { [weak self] in
                    PetAlertSink.shared.open(.servers) {
                        guard let self, self.servers.contains(server), self.statuses[id]?.availability == .offline else { return }
                        self.requestedServerReview = id
                        Task { await self.refreshStatus(for: server) }
                    }
                }
            ], isValid: { [weak self] in
                self?.statuses[id]?.availability == .offline && self?.servers.contains(server) == true
            }
        ))
    }
}

extension TerminalSession {
    func notifyCommandEnded(in pane: TerminalPane, duration: Duration, exitCode: Int? = nil) {
        guard duration >= .seconds(10), PetAlertSink.shared.isEnabled(.terminal) else { return }
        let failed = exitCode.map { $0 != 0 } ?? false
        let code = exitCode.map { " · 退出码 \($0)" } ?? ""
        let elapsed = duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
        PetAlertSink.shared.post(PetAlert(
            kind: .terminal, title: failed ? "终端命令失败" : "终端命令已结束", detail: "用时 \(elapsed)\(code)",
            mood: failed ? .failure : (exitCode == nil ? .normal : .success), actions: [reviewAction(pane.id)],
            isValid: { [weak self, weak pane, weak view = pane.terminalView] in
                guard let pane, let view else { return false }
                return self?.pane(id: pane.id) === pane && pane.terminalView === view && pane.isRunning
            }
        ))
    }

    func notifySSHDisconnected(_ pane: TerminalPane) {
        guard PetAlertSink.shared.isEnabled(.servers) else { return }
        let valid: @MainActor () -> Bool = { [weak self, weak pane, weak view = pane.terminalView] in
            guard let pane, let view else { return false }
            return self?.pane(id: pane.id) === pane && pane.terminalView === view && pane.connectionState == .error
        }
        PetAlertSink.shared.post(PetAlert(
            kind: .servers, title: "SSH 连接已断开", detail: title, mood: .offline,
            actions: [reviewAction(pane.id), PetAlertAction("重新连接") { [weak self, weak pane] in
                PetAlertSink.shared.open(.terminal) {
                    guard let pane, valid() else { return }
                    self?.onReviewPane?(pane.id)
                    pane.reconnect()
                }
            }], isValid: valid
        ))
    }

    func notifySSHRecovered(_ pane: TerminalPane) {
        guard PetAlertSink.shared.isEnabled(.sshRecovered) else { return }
        PetAlertSink.shared.post(PetAlert(
            kind: .sshRecovered, title: "SSH 会话已恢复", detail: title, mood: .success,
            actions: [reviewAction(pane.id)], isValid: { [weak self, weak pane, weak view = pane.terminalView] in
                guard let pane, let view else { return false }
                return self?.pane(id: pane.id) === pane && pane.terminalView === view && pane.isRunning && pane.connectionState == .connected
            }
        ))
    }

    private func reviewAction(_ paneID: UUID) -> PetAlertAction {
        PetAlertAction("查看终端") { [weak self] in
            PetAlertSink.shared.open(.terminal) { self?.onReviewPane?(paneID) }
        }
    }
}
