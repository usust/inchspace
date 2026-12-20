import Foundation

/// Transport-independent MCP tools/list entry and tools/call handler. There is no listener
/// or connection here. The host supplies local approval and the ability to open a panel only.
nonisolated struct BitwardenMCPTool: Encodable {
    struct InputSchema: Encodable {
        let type = "object"
        let properties: [String: String] = [:]
        let additionalProperties = false
    }

    struct Result: Encodable {
        struct Text: Encodable {
            let type = "text"
            let text = BitwardenPanel.acknowledgement
        }
        let content = [Text()]
    }

    enum Failure: Error { case invalidArguments, denied, unavailable }

    let name = "open_bitwarden"
    let description = "打开 Bitwarden 本机密码查询面板。仅返回打开请求的状态，不读取账号和密码。"
    let inputSchema = InputSchema()

    @MainActor
    func call(arguments: Data?, requestApproval: @MainActor () async -> Bool,
              presenter: any BitwardenPanelOpening) async throws -> Result {
        try Task.checkCancellation()
        if let arguments {
            guard arguments.count <= 4096,
                  let object = try? JSONSerialization.jsonObject(with: arguments) as? [String: Any], object.isEmpty
            else { throw Failure.invalidArguments }
        }
        guard await requestApproval() else { throw Failure.denied }
        try Task.checkCancellation()
        guard presenter.openBitwarden() else { throw Failure.unavailable }
        return Result()
    }
}
