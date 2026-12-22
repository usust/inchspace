import Foundation

/// Uses the same workspace, journal and run as the archive page. Never bootstrap from chat:
/// the page's normal bootstrap may recover pending moves or start its existing watcher.
@MainActor
struct AIChatArchiveTools {
    let model: ArchiveViewModel

    private struct Selection: Encodable {
        let revision: UUID
        let configuration: ArchiveConfiguration
        let identity: ArchiveDirectoryIdentity?
        let provider: TerminalAIProviderProfile?
    }

    func unavailableReason(for tool: AIChatTool) -> String? {
        guard tool != .archiveStatus else { return nil }
        if model.loadError != nil { return "归档记录载入失败，请前往「自动归档」重试。" }
        guard model.isReady else { return "工作区尚未载入。打开「自动归档」可能恢复上次的操作，并按已有监听设置立即整理。" }
        guard model.screen == .dashboard, model.hasArchiveConsent else {
            return "请先在「自动归档」选择工作区并确认 AI 授权。可选择仅整理一次或持续监视。"
        }
        switch tool {
        case .archivePause:
            return model.isWatching ? nil : "当前没有运行中的归档监听。"
        case .archiveCancel:
            return model.canCancelRun ? nil : "当前没有可停止的整理任务。"
        case .archiveOrganize, .archivePreview:
            guard model.canInspectWorkspace else { return "工作区正在处理其他操作，请稍后重试。" }
            guard model.workspaceScope != nil else { return "请在「自动归档」重新选择并授权一个可用的整理目录。" }
            if tool == .archiveOrganize {
                guard model.archiveProvider != nil else { return "请在「设置 → AI」配置可供自动归档使用的默认模型。" }
                guard model.archiveModelDisclosure != nil else {
                    return "自动归档仅允许 HTTPS 或本机 HTTP 服务，请在「设置 → AI」检查默认模型地址。"
                }
            }
            return nil
        default: return "此工具不适用于自动归档。"
        }
    }

    func targets(for tool: AIChatTool) throws -> [AIChatToolTarget] {
        guard tool != .archiveStatus, unavailableReason(for: tool) == nil, let folder = model.workspace else { return [] }
        let provider = tool == .archiveOrganize ? model.archiveProvider : nil
        let selection = Selection(revision: model.workspaceRevision, configuration: model.state.configuration,
                                  identity: model.workspaceScope?.identity, provider: provider)
        var lines = ["整理目录 · \(folder.url.path)"]
        let disclosure = tool == .archiveOrganize ? model.archiveModelDisclosure : nil
        if tool == .archiveOrganize {
            // Pin the planner destination next to its checkbox, outside the scrolling detail.
            guard disclosure != nil else { throw AIChatToolError.unavailable }
            lines.append(ArchiveViewModel.dataNotice + "此步骤发生在选择是否分享聊天摘要之前。")
            lines.append(ArchiveViewModel.changesNotice)
        }
        lines.append(model.isWatching ? "已开启监听，文件变化可能触发后续整理。" : "未开启监听")
        let snapshot = try AIChatToolTarget.Snapshot(id: folder.id, title: folder.url.lastPathComponent,
                                                     detail: lines.joined(separator: "\n"), configuration: selection,
                                                     disclosure: disclosure)
        return [.archive(snapshot, tool: tool)]
    }

    func execute(_ tool: AIChatTool, target: AIChatToolTarget?) async throws -> AIChatToolOutput {
        try Task.checkCancellation()
        if tool == .archiveStatus {
            guard target == nil else { throw AIChatToolError.staleTarget }
            return .init(summary)
        }
        guard let target else { throw AIChatToolError.staleTarget }
        try validate(tool, target)
        switch tool {
        case .archivePause:
            model.setWatching(false)
            return .init("归档监听已暂停，当前整理不会因此停止。")
        case .archiveCancel:
            model.cancelRun()
            return .init("已请求停止本次整理。已完成的更改不会自动撤销，监听设置不变。", submitted: true)
        case .archivePreview, .archiveOrganize:
            guard let scope = model.workspaceScope, await model.isCurrentWorkspace(scope) else {
                try Task.checkCancellation()
                throw AIChatToolError.staleTarget
            }
            try validate(tool, target)
            do {
                if tool == .archiveOrganize {
                    try model.organizeOnce(scope)
                    return .init("已向自动归档提交一次增量整理请求。请在自动归档中核实进度和结果，停止对话不会停止整理。", submitted: true)
                }
                let preview = try await model.previewWorkspace(scope)
                try validate(tool, target)
                let notice = preview.partial ? "部分目录项被跳过或超出扫描上限，以下仅为已扫描部分。" : ""
                return .init(notice + "归档预览共 \(preview.scanned) 个文件，预计新增或变动待审 \(preview.newOrChanged) 个，另有 \(preview.unresolved) 个旧记录可能复核。仅检查元数据，未整理。")
            } catch is CancellationError { throw CancellationError() }
            catch let safe as AIChatToolError { throw safe }
            catch { throw AIChatToolError.executionFailed }
        default: throw AIChatToolError.invalidCall
        }
    }

    private func validate(_ tool: AIChatTool, _ target: AIChatToolTarget) throws {
        try Task.checkCancellation()
        guard try targets(for: tool).contains(target) else { throw AIChatToolError.staleTarget }
    }

    private var summary: String {
        if model.loadError != nil { return "自动归档记录载入失败，请在自动归档中重试。" }
        guard model.isReady else { return "工作区尚未载入。打开自动归档可能恢复上次的操作，并按已有监听设置立即整理。" }
        guard model.screen == .dashboard, model.hasArchiveConsent else { return "自动归档尚未完成工作区授权。" }
        let status: String
        if model.isRunning { status = model.canCancelRun ? "正在整理" : "正在停止" }
        else if case .failed = model.activity { status = "操作失败" }
        else if case .working = model.activity { status = "处理中" }
        else { status = "空闲" }
        let stats = model.workspaceStats
        let info = stats.total == 0 ? "暂无记录" : "共 \(stats.total) 项，\(stats.summary)"
        return "自动归档\(status)，监听\(model.isWatching ? "已开启" : "未开启")。工作区缓存\(info)。"
    }
}
