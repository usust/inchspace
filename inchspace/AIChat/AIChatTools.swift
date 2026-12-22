import Foundation

/// Only the registry owns function names. Business objects never enter a model request.
nonisolated enum AIChatTool: String, CaseIterable, Codable, Sendable {
    case tasks = "runner_status", port = "local_port_status", environments = "python_environments"
    case terminals = "terminal_summary", servers = "server_status", zipPreview = "zip_preview"
    case openTerminal = "open_terminal", openPython = "open_python_terminal", connect = "connect_server"
    case startTask = "start_task", stopTask = "stop_task", restartTask = "restart_task", zipClean = "zip_clean_copy"
    case syncStatus = "sync_status", syncDetail = "sync_task_status", syncDraft = "new_sync_draft"
    case syncRun = "sync_once", syncPause = "pause_auto_sync", syncResume = "resume_auto_sync", syncCancel = "cancel_sync"
    case archiveStatus = "archive_status", archivePreview = "archive_preview", archiveOrganize = "archive_organize_once"
    case archiveCancel = "cancel_archive", archivePause = "pause_archive_watcher"
    case hostsSummary = "hosts_summary", environmentSummary = "shell_variable_summary", pathSummary = "path_summary"
    case sleepSettings = "sleep_settings", portSummary = "local_port_summary", pythonValidate = "check_python_environment"
    case taskDetail = "runner_task_status", serviceSummary = "local_service_status"
    case pauseTask = "pause_task", resumeTask = "resume_task", serverDetail = "server_metrics"
    case remoteSummary = "remote_file_status", cancelTransfer = "cancel_file_transfer", xenSummary = "xen_summary"
    case hotspotStatus = "hotspot_readiness", translationStatus = "translation_status", translateImage = "open_image_translation"
    case launchpadSummary = "launchpad_summary", openFavorite = "open_favorite", codexSummary = "codex_chat_counts"
    case appLanguages = "app_languages", inspectionSummary = "app_check_summary"
    case openBitwarden = "open_bitwarden"
    case findSettings = "find_settings", readSettings = "read_settings"
    case updateSettings = "update_settings", undoSettings = "undo_settings"

    var isConfiguration: Bool { [.findSettings, .readSettings, .updateSettings, .undoSettings].contains(self) }

    enum Resource: String {
        case none = "", task = "任务", server = "服务器", environment = "环境", zip = "ZIP"
        case sync = "同步任务", archive = "工作区", transfer = "传输", favorite = "收藏", app = "应用"
    }
    var resource: Resource {
        switch self {
        case .taskDetail, .startTask, .stopTask, .restartTask, .pauseTask, .resumeTask: .task
        case .openPython, .pythonValidate: .environment
        case .connect, .serverDetail, .syncDraft: .server
        case .zipPreview, .zipClean: .zip
        case .syncDetail, .syncRun, .syncPause, .syncResume, .syncCancel: .sync
        case .archivePreview, .archiveOrganize, .archivePause, .archiveCancel: .archive
        case .cancelTransfer: .transfer
        case .openFavorite: .favorite
        case .appLanguages: .app
        default: .none
        }
    }

    var destination: SidebarDestination {
        switch self {
        case .tasks, .taskDetail, .serviceSummary, .startTask, .stopTask, .restartTask, .pauseTask, .resumeTask: .runner
        case .terminals, .openTerminal: .terminal
        case .environments, .pythonValidate, .openPython: .pythonEnvironments
        case .servers, .serverDetail, .xenSummary, .connect: .servers
        case .zipPreview, .zipClean: .archiveCleaner
        case .syncStatus, .syncDetail, .syncRun, .syncPause, .syncResume, .syncCancel, .syncDraft: .fileSync
        case .archiveStatus, .archivePreview, .archiveOrganize, .archivePause, .archiveCancel: .autoArchive
        case .remoteSummary, .cancelTransfer: .remoteFiles
        case .hostsSummary: .developer
        case .environmentSummary, .pathSummary: .environmentVariables
        case .port, .portSummary: .portManager
        case .sleepSettings: .sleepConfiguration
        case .hotspotStatus: .hotspot
        case .translationStatus, .translateImage: .screenTranslation
        case .launchpadSummary, .openFavorite: .workspace
        case .codexSummary: .codexChats
        case .appLanguages: .appLanguage
        case .inspectionSummary: .appRepair
        case .openBitwarden: .bitwarden
        case .findSettings, .readSettings, .updateSettings, .undoSettings: .aiChat
        }
    }

    var isOperation: Bool {
        switch self {
        case .findSettings, .readSettings, .tasks, .port, .environments, .terminals, .servers, .zipPreview, .syncStatus, .syncDetail,
             .archiveStatus, .archivePreview, .hostsSummary, .environmentSummary, .pathSummary, .sleepSettings,
             .portSummary, .pythonValidate, .taskDetail, .serviceSummary, .serverDetail, .remoteSummary, .xenSummary,
             .hotspotStatus, .translationStatus, .launchpadSummary, .codexSummary, .appLanguages, .inspectionSummary: false
        case .updateSettings, .undoSettings, .openTerminal, .openPython, .connect, .startTask, .stopTask, .restartTask, .zipClean,
             .syncDraft, .syncRun, .syncPause, .syncResume, .syncCancel, .archiveOrganize, .archivePause, .archiveCancel,
             .pauseTask, .resumeTask, .cancelTransfer, .translateImage, .openFavorite, .openBitwarden: true
        }
    }

    var title: String {
        switch self {
        case .tasks: "查询运行中心任务"
        case .port: "检查本机端口"
        case .environments: "统计 Python 环境"
        case .terminals: "统计终端会话"
        case .servers: "查询服务器缓存状态"
        case .zipPreview: "预览 ZIP 清理"
        case .openTerminal: "打开本地终端"
        case .openPython: "打开 Python 终端"
        case .connect: "连接已保存的服务器"
        case .startTask: "启动任务"
        case .stopTask: "停止任务"
        case .restartTask: "重启任务"
        case .zipClean: "生成干净的 ZIP 副本"
        case .syncStatus: "汇总文件同步状态"
        case .syncDetail: "查询单个同步任务"
        case .syncDraft: "打开新建同步任务表单"
        case .syncRun: "立即从服务器同步一次"
        case .syncPause: "暂停自动同步"
        case .syncResume: "恢复自动同步"
        case .syncCancel: "取消本次文件同步"
        case .archiveStatus: "查询自动归档状态"
        case .archivePreview: "预览待归档文件数量"
        case .archiveOrganize: "执行一次增量归档"
        case .archiveCancel: "停止本次归档"
        case .archivePause: "暂停归档监听"
        case .hostsSummary: "检查 Hosts 重复映射"
        case .environmentSummary: "检查 Shell 环境变量声明"
        case .pathSummary: "检查 PATH 重复项"
        case .sleepSettings: "查询系统与屏幕休眠时间"
        case .portSummary: "汇总本机端口占用"
        case .pythonValidate: "检查 Python 环境结构"
        case .taskDetail: "查看单个运行任务资源占用"
        case .serviceSummary: "汇总本机服务缓存状态"
        case .pauseTask: "暂停运行中心任务"
        case .resumeTask: "继续运行中心任务"
        case .serverDetail: "查看单台服务器缓存指标"
        case .remoteSummary: "查询远程文件传输状态"
        case .cancelTransfer: "取消一项远程文件传输"
        case .xenSummary: "汇总 Xen 集群与虚拟机状态"
        case .hotspotStatus: "检查热点共享准备情况"
        case .translationStatus: "检查系统英译中模型"
        case .translateImage: "选择图片进行本机翻译"
        case .launchpadSummary: "统计启动台收藏"
        case .openFavorite: "打开启动台收藏"
        case .codexSummary: "统计 Codex 对话缓存"
        case .appLanguages: "查询应用支持的语言"
        case .inspectionSummary: "汇总应用修复检测记录"
        case .openBitwarden: "查询 Bitwarden 密码"
        case .findSettings: "查找应用配置项"
        case .readSettings: "读取应用配置"
        case .updateSettings: "批量修改应用配置"
        case .undoSettings: "撤销上次配置修改"
        }
    }

    var detail: String {
        switch self {
        case .tasks: "统计运行中心已有任务的数量与运行状态，不读取日志。"
        case .port: "查询这台 Mac 上指定端口的占用情况，不结束进程。"
        case .environments: "统计已保存的 Python 环境，不运行解释器。"
        case .terminals: "统计本地与远程终端会话，不读取屏幕或命令。"
        case .servers: "统计已保存服务器的缓存状态，不发起网络连接。"
        case .zipPreview: "统计所选 ZIP 的条目和可清理的 macOS 元数据，不解压或写入。"
        case .openTerminal: "在内置终端打开新的本地会话，不输入命令。"
        case .openPython: "打开内置终端并激活所选的 Python 环境。"
        case .connect: "使用已保存的配置在内置终端发起 SSH 连接。"
        case .startTask: "用运行中心保存的命令和环境启动所选任务。"
        case .stopTask: "请求停止所选任务，可能中断正在进行的工作。"
        case .restartTask: "请求停止并重新启动所选任务，服务可能短暂中断。"
        case .zipClean: "清理 ZIP 中的 macOS 元数据，在原目录另存副本。保留原件，无匹配时不写入。"
        case .syncStatus: "统计文件同步的启用、暂停、传输中和失败数量，不连接服务器。"
        case .syncDetail: "查看所选同步任务的模式、自动计划和最近结果，不连接服务器或返回日志。"
        case .syncDraft: "带入所选服务器，前往文件同步填写新任务。需要你指定目录并手动保存，当前不会传输文件。"
        case .syncRun: "从所选服务器拉取文件到 Mac，可能覆盖本机同名文件。只执行一次，自动计划保持不变。"
        case .syncPause: "暂停所选任务的自动计划并请求取消当前传输。已经写入的文件会保留。"
        case .syncResume: "持续启用所选任务的自动计划，可能立即传输、覆盖本机同名文件或在服务器上启动已配置的监听程序。"
        case .syncCancel: "仅取消此次同步，保留已写入的文件，后续仍按原计划运行。"
        case .archiveStatus: "查看已载入的工作区、整理进度和监听状态，不启动归档或扫描目录。"
        case .archivePreview: "只在本机检查已授权目录的文件元数据，估算待整理数量，不移动文件或请求归档模型。"
        case .archiveOrganize: "归档模型将接收文件信息并规划一次增量整理。归档服务会移动、重命名或合并文件和目录，可能新建或移除空目录。"
        case .archiveCancel: "请求停止正在执行的整理。不会撤销已完成的更改，后续监听保持不变。"
        case .archivePause: "停止监听工作区变化，当前整理会继续。需要在自动归档中重新启用监听。"
        case .hostsSummary: "读取本机 Hosts，统计启用、停用、重复及多地址映射。不返回主机名或 IP。"
        case .environmentSummary: "静态检查常用 Shell 配置，统计启用、停用和重复的变量声明。不执行脚本或返回变量名和值。"
        case .pathSummary: "统计 inchspace 当前 PATH 的目录、重复项与空项，不返回具体路径。"
        case .sleepSettings: "读取 Mac 电池及外接电源的系统睡眠和屏幕休眠设置，不修改系统。"
        case .portSummary: "统计本机 TCP 监听和 UDP 占用的端口数量，不返回进程、地址或端口清单。"
        case .pythonValidate: "检查所选 venv 目录、激活文件、解释器和工作目录，不执行 Python 或安装依赖。"
        case .taskDetail: "查看任务运行状态及已有的 CPU、内存、运行时间或退出码，不读取命令输出。"
        case .serviceSummary: "统计运行中心已缓存的本机服务状态，不刷新、启动或停止服务。"
        case .pauseTask: "挂起所选任务进程。服务可能暂时不可用，已占用的资源可能仍会保留。"
        case .resumeTask: "让所选已暂停的任务进程继续运行。"
        case .serverDetail: "读取所选服务器已有的在线状态和 CPU、内存、磁盘使用率，不发起连接。"
        case .remoteSummary: "查看远程文件当前标签的连接状态及传输统计，不连接服务器或列出文件。"
        case .cancelTransfer: "请求取消当前标签中所选的单次文件传输并清除该任务的断点。队列中下一项可能随即开始。文件同步计划保持不变。"
        case .xenSummary: "只统计已有 Xen 集群、连接及虚拟机缓存状态，不连接或控制虚拟机。"
        case .hotspotStatus: "检查 Mac 的网络路径与 Wi-Fi 共享条件，不修改网络，也不读取热点名称或密码。"
        case .translationStatus: "检查 macOS 英文到简体中文的翻译模型是否已安装，不下载模型。"
        case .translateImage: "打开系统选图面板，选择后由本机截图翻译处理。首次翻译可能提示下载语言包。聊天不会收到图片或译文。"
        case .launchpadSummary: "统计启动台中的应用、目录、网站和分组数量，不返回名称或地址。"
        case .openFavorite: "打开已收藏的应用、目录或网页。可能启动应用或通过默认浏览器访问所选网站。"
        case .codexSummary: "统计本次使用期间 Codex 对话页面上次载入的归档和未归档数量，不读取对话内容。"
        case .appLanguages: "读取所选应用声明的本地化语言，不启动应用或更改语言偏好。"
        case .inspectionSummary: "查看应用修复页面最近一次检测的数量及异常计数，不扫描或修改应用。"
        case .findSettings: "按模块名或关键词获取支持的字段、取值范围和类型。"
        case .readSettings: "查询指定字段当前的配置。私密内容仅在本机显示。"
        case .updateSettings: "一次提交所有相关修改，保存后自动核实。支持按字段恢复默认值。"
        case .undoSettings: "撤销当前对话中上次可恢复的修改，跳过之后又被修改的字段。"
        case .openBitwarden: "自动查询并在对话中列出匹配的登录项。账号和密码仅在本机查看和复制，不会保存到聊天记录或发给模型。"
        }
    }

    var example: String {
        switch self {
        case .tasks: "帮我查询运行中心有多少个任务，其中几个正在运行？"
        case .port: "检查本机端口 8080 是否被占用。"
        case .syncStatus: "请汇总文件同步任务，告诉我有几个正在同步、几个已暂停、几个最近失败。"
        case .syncRun: "将我选择的同步任务从服务器拉取到 Mac 一次，保持自动计划不变。"
        case .syncDetail: "检查我选择的文件同步任务，说明同步模式和最近一次结果。"
        case .archivePreview: "预览当前归档工作区，估算有多少文件需要整理。先不要移动文件。"
        case .archiveOrganize: "请对我选择的自动归档工作区执行一次增量整理。"
        case .hostsSummary: "帮我检查本机 Hosts 中的重复映射和多地址情况。"
        case .pathSummary: "检查当前 PATH 是否有重复项或空项。"
        case .environmentSummary: "检查 Shell 环境变量，统计重复定义和已停用的声明。"
        case .zipPreview: "预览我选择的 ZIP 里有多少项 macOS 元数据可以清理。"
        case .zipClean: "清理我选择的 ZIP 中的 macOS 元数据，另存副本并保留原件。"
        case .connect: "用内置终端连接我选择的已保存服务器。"
        case .taskDetail: "查询我在运行中心选定任务的 CPU、内存占用和运行时间。"
        case .openPython: "打开终端并激活我选定的 Python 环境。"
        case .translateImage: "打开图片翻译，让我选择一张图片在本机翻译。"
        case .findSettings: "有哪些桌宠设置可以调整？"
        case .readSettings: "查看启动台的行列数和终端字号。"
        case .updateSettings: "把启动台改为 4 行 6 列，终端字号调到 15，桌宠气泡停留 10 秒。"
        case .undoSettings: "撤销刚才的配置修改。"
        case .openBitwarden: "GitHub 的密码是什么？"
        default: "请调用 inchspace 的「\(title)」工具。"
        }
    }

    var schema: AIChatToolSchema { schema(compact: false) }

    func schema(compact: Bool) -> AIChatToolSchema {
        let description: String = switch self {
        case .findSettings: "按关键词查配置key和类型"
        case .readSettings: "批量读取配置，target为对象原名"
        case .updateSettings: "一次提交全部更改，每项填value或reset=true，target为对象原名"
        default: title
        }
        return .init(name: rawValue, description: description, takesPort: self == .port,
                     takesQuery: self == .openBitwarden || self == .findSettings, compact: compact)
    }
}

nonisolated struct AIChatToolSchema: Encodable, Sendable {
    private struct Function: Encodable, Sendable {
        let name: String
        let description: String?
        let parameters: Parameters?
    }
    private struct Parameters: Encodable, Sendable {
        struct Port: Encodable, Sendable {
            let type = "integer"
            let minimum = 1
            let maximum = 65535
        }
        struct Query: Encodable, Sendable {
            let type = "string"
            let description: String?
            let minLength = 1
            let maxLength = 128
        }
        struct Entries: Encodable, Sendable {
            struct Element: Encodable, Sendable {
                struct Scalar: Encodable, Sendable { let type: [String] = ["string", "boolean", "number"] }
                struct Fields: Encodable, Sendable {
                    let key = ["type": "string"]
                    let target = ["type": "string"]
                    let value: Scalar?
                    let reset: [String: String]?
                }
                let type = "object"
                let properties: Fields
                let required = ["key"]
                let additionalProperties = false
            }
            let type = "array"
            let minItems = 1
            let maxItems = 12
            let items: Element
            init(write: Bool) {
                items = .init(properties: .init(value: write ? .init() : nil, reset: write ? ["type": "boolean"] : nil))
            }
        }
        struct Properties: Encodable, Sendable {
            let port: Port?
            let query: Query?
            let fields: Entries?
            let changes: Entries?
        }
        let type = "object"
        let properties: Properties
        let required: [String]
        let additionalProperties = false
    }
    private let type = "function"
    private let function: Function

    func acceptsEmptyArguments(named name: String) -> Bool {
        function.name == name && (function.parameters?.required.isEmpty ?? true)
    }

    init(name: String, description: String, takesPort: Bool, takesQuery: Bool = false, compact: Bool = false) {
        // Chat Completions defines an omitted parameters field as a zero-argument function.
        let read = name == AIChatTool.readSettings.rawValue, write = name == AIChatTool.updateSettings.rawValue
        let find = name == AIChatTool.findSettings.rawValue
        let empty = !takesPort && !takesQuery && !read && !write
        let parameters = compact && empty ? nil : Parameters(
            properties: .init(port: takesPort ? .init() : nil,
                              query: takesQuery ? .init(description: find ? nil : "本次提问中的网站或应用名，勿传凭据") : nil,
                              fields: read ? .init(write: false) : nil, changes: write ? .init(write: true) : nil),
            required: takesPort ? ["port"] : find ? ["query"] : read ? ["fields"] : write ? ["changes"] : [])
        function = Function(name: name, description: compact && empty ? nil : description, parameters: parameters)
    }
}

nonisolated struct AIChatToolAction: Hashable, Sendable {
    let tool: AIChatTool
    let port: Int?
    let bitwardenQuery: String?
    let config: AIConfigArguments?

    init(tool: AIChatTool, port: Int? = nil, bitwardenQuery: String? = nil, config: AIConfigArguments? = nil) {
        self.config = config
        self.tool = tool
        self.port = port
        self.bitwardenQuery = bitwardenQuery
    }

    var title: String { port.map { "\(tool.title) · \($0)" } ?? tool.title }

    /// The allowed JSON shapes are deliberately narrow. Decoders can silently accept
    /// duplicate keys, floats, extra properties or a Boolean bridged to NSNumber.
    init(call: AIChatToolCall, allowed: [AIChatTool]) throws {
        guard let tool = AIChatTool(rawValue: call.name), allowed.contains(tool),
              call.arguments.utf8.count <= 4096 else { throw AIChatToolError.invalidCall }
        let json = call.arguments
        if tool.isConfiguration && tool != .undoSettings {
            self.init(tool: tool, config: try AIConfigArguments(tool: tool, json: json))
        } else if tool == .port {
            let pattern = #"\A[ \t\r\n]*\{[ \t\r\n]*"port"[ \t\r\n]*:[ \t\r\n]*[1-9][0-9]{0,4}[ \t\r\n]*\}[ \t\r\n]*\z"#
            guard json.range(of: pattern, options: .regularExpression) != nil,
                  let port = Int(json.filter(\.isNumber)), (1...65535).contains(port) else { throw AIChatToolError.invalidCall }
            self.init(tool: tool, port: port)
        } else if tool == .openBitwarden, json.contains("\"") {
            // Check the exact one-key shape before decoding string escapes. No item IDs,
            // vault actions, credentials or flags to reveal/copy are accepted as parameters.
            let pattern = #"\A[ \t\r\n]*\{[ \t\r\n]*"query"[ \t\r\n]*:[ \t\r\n]*"(?:[^"\\]|\\.)*"[ \t\r\n]*\}[ \t\r\n]*\z"#
            guard json.range(of: pattern, options: .regularExpression) != nil,
                  let arguments = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)),
                  let query = arguments["query"], (1...128).contains(query.unicodeScalars.count),
                  query.range(of: #"\A[\p{L}\p{N}][\p{L}\p{N}\p{M} ._+\-]*\z"#, options: .regularExpression) != nil
            else { throw AIChatToolError.invalidCall }
            self.init(tool: tool, bitwardenQuery: query.trimmingCharacters(in: .whitespaces))
        } else {
            guard json.range(of: #"\A[ \t\r\n]*\{[ \t\r\n]*\}[ \t\r\n]*\z"#, options: .regularExpression) != nil
            else { throw AIChatToolError.invalidCall }
            self.init(tool: tool)
        }
    }
}

nonisolated struct AIChatToolOutput: Sendable {
    let summary: String
    let file: URL?
    let submitted: Bool

    init(_ summary: String, file: URL? = nil, submitted: Bool = false) {
        self.summary = summary
        self.file = file
        self.submitted = submitted
    }
}

nonisolated enum AIChatToolError: LocalizedError, Equatable {
    case previewOnly, replay
    case invalidSetting(String, String)
    case staleTarget, unavailable, executionFailed, invalidCall, unsupported, insufficientContext, limit, timeout, oversized, invalidReply, incompleteReply

    var errorDescription: String? {
        switch self {
        case .previewOnly: "没有明确的修改指令，未执行更改。请直接说明需要更改的配置和目标值。"
        case .invalidSetting(let title, let hint): "\(title)的取值不符合要求，请使用\(hint)。本批配置未修改。"
        case .replay: "此操作已执行或已提交，重试回答不会重复执行。请先核实结果。"
        case .staleTarget: "目标或状态已改变，请核实后重新选择。"
        case .unavailable: "此工具或目标暂不可用，请检查对应的应用模块。"
        case .executionFailed: "工具执行失败，请在对应的应用模块中检查。"
        case .invalidCall: "模型请求了未授权的工具或参数无效，已阻止本批调用。"
        case .unsupported: "此模型或接口不支持工具调用。请切换模型，或关闭「智能助手」后重试。"
        case .insufficientContext: "当前上下文预算放不下问题和内置工具。请在模型选择器中调高预算，或关闭「智能助手」后发送。"
        case .limit: "模型请求了重复操作或超出本轮调用上限，已停止后续调用。"
        case .timeout: "等待确认或执行工具超时。已提交的操作可能继续，请先核实结果。"
        case .oversized: "工具结果超过本轮限制，未发送给模型。"
        case .invalidReply: "未收到有效的回答或工具请求，本次未执行工具。请检查模型和接口是否支持流式工具调用，或关闭「智能助手」后重试。"
        case .incompleteReply: "模型没有返回完整回答。请先查看上方的工具记录，已提交的操作不会自动重试。"
        }
    }
}

/// Only anonymous summaries are stored on the assistant row. No file URLs, selections,
/// authorization tokens, raw arguments, service errors or protocol messages are persisted.
nonisolated struct AIChatToolRecord: Codable, Equatable, Identifiable, Sendable {
    enum State: String, Codable, Sendable {
        case waiting, running, completed, submitted, failed, denied, cancelled, interrupted
        var title: String {
            switch self {
            case .waiting: "待确认"
            case .running: "执行中"
            case .completed: "已完成"
            case .submitted: "已提交"
            case .failed: "失败"
            case .denied: "已拒绝"
            case .cancelled: "已取消"
            case .interrupted: "已中断，请核实结果"
            }
        }
    }
    enum Sharing: String, Codable, Sendable { case pending, permitted, withheld }
    var id = UUID()
    var date = Date()
    let tool: AIChatTool
    var state: State = .waiting
    var summary: String?
    var sharing: Sharing?

    mutating func interrupt() {
        if state == .waiting { state = .cancelled }
        if state == .running { state = .interrupted }
        if sharing == .pending { sharing = .withheld }
    }
}
