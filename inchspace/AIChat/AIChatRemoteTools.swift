import Foundation

/// Exposes only the existing queue and connection state. The adapter cannot initiate an
/// upload, contact the server, refresh a listing or accept a host identity.
@MainActor
protocol AIChatRemoteModel: AnyObject {
    var connectionState: RemoteConnectionState { get }
    var connectionGeneration: UUID { get }
    var selectedServerID: UUID? { get }
    var transfers: TransferManager { get }
}

extension RemoteFileViewModel: AIChatRemoteModel {}

extension RemoteFileWorkspace: AIChatRemoteModel {
    var connectionState: RemoteConnectionState { active.connectionState }
    var connectionGeneration: UUID { active.connectionGeneration }
    var selectedServerID: UUID? { active.selectedServerID }
}

@MainActor
struct AIChatRemoteTools {
    let model: any AIChatRemoteModel

    private var currentQueue: [FileTransfer] {
        model.transfers.transfers.filter {
            $0.connectionGeneration == model.connectionGeneration || ($0.connectionGeneration == nil && $0.serverName == nil)
        }
    }

    private struct Selection: Encodable {
        let connection: UUID
        let server: UUID?
        let connectionState: String
        let attempt: UUID
        let direction: String
        let state: String
        let source: String
        let destination: String
        let totalBytes: Int64
    }

    private var connectionStatus: String {
        switch model.connectionState {
        case .connected: "已连接"
        case .connecting: "正在连接"
        case .disconnected: "未连接"
        case .failed: "连接失败"
        }
    }

    func targets(for tool: AIChatTool) throws -> [AIChatToolTarget] {
        switch tool {
        case .remoteSummary: return []
        case .cancelTransfer: return try currentQueue.compactMap(selection)
        default: throw AIChatToolError.invalidCall
        }
    }

    private func selection(_ item: FileTransfer) throws -> AIChatToolTarget? {
        guard item.canCancel else { return nil }
        // Progress and speed may change while the card is open. A new connection,
        // attempt or transition from waiting to transferring needs a new approval.
        let identity = Selection(connection: model.connectionGeneration, server: model.selectedServerID,
                                 connectionState: connectionStatus, attempt: item.attemptID,
                                 direction: item.direction.rawValue, state: item.state.rawValue,
                                 source: item.source, destination: item.destination, totalBytes: item.totalBytes)
        let uploading = item.direction == .upload
        let direction = uploading ? "上传" : "下载"
        let detail = "\(item.state.title) · \(uploading ? "本机 → 远程" : "远程 → 本机")"
            + "\n来源 \(String(reflecting: item.source))\n目标 \(String(reflecting: item.destination))"
            + (item.isResumable ? "\n取消会清除该任务的断点。" : "")
        return .transfer(try .init(id: item.id, title: "\(direction) · \(String(reflecting: item.filename))",
                                   detail: detail, configuration: identity))
    }

    func execute(_ tool: AIChatTool, target: AIChatToolTarget?) async throws -> AIChatToolOutput {
        try Task.checkCancellation()
        let queue = currentQueue
        switch tool {
        case .remoteSummary:
            guard target == nil else { throw AIChatToolError.staleTarget }
            let uploads = queue.filter { $0.direction == .upload }.count
            let counts = queue.reduce(into: [TransferState: Int]()) { $0[$1.state, default: 0] += 1 }
            let states: [TransferState] = [.waiting, .transferring, .paused, .completed, .failed, .cancelled]
            let summary = states.map { "\($0.title) \(counts[$0, default: 0])" }.joined(separator: "，")
            return .init("远程文件\(connectionStatus)。当前标签的传输队列共 \(queue.count) 项，上传 \(uploads) 项，下载 \(queue.count - uploads) 项。\(summary)。")
        case .cancelTransfer:
            guard case .transfer(let approved) = target,
                  let item = queue.first(where: { $0.id == approved.id }),
                  try selection(item) == target else { throw AIChatToolError.staleTarget }
            try Task.checkCancellation()
            model.transfers.cancel(item.id)
            let direction = item.direction == .upload ? "上传" : "下载"
            return .init("已请求取消选中的\(direction)，不会回滚已写入的文件。请在远程文件中核实结果。", submitted: true)
        default: throw AIChatToolError.invalidCall
        }
    }
}
