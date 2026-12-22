import Foundation

enum EnvironmentVariableType: String, Sendable {
    case normal
    case path
}

enum EnvironmentVariableStatus: Sendable, Equatable {
    case valid
    case disabled
    case readOnly
    case exportedToPath
    case missingDirectory
    case unavailable
}

nonisolated struct EnvironmentVariableSource: Identifiable, Hashable, Sendable {
    let id: String
    let fileURL: URL?
    let displayName: String
    let value: String
    let line: Int?
    let isManaged: Bool
    let isProcessEnvironment: Bool
    let isEnabled: Bool
    let isExportedToPath: Bool

    nonisolated init(
        fileURL: URL?,
        displayName: String,
        value: String,
        line: Int? = nil,
        isManaged: Bool = false,
        isProcessEnvironment: Bool = false,
        isEnabled: Bool = true,
        isExportedToPath: Bool = false
    ) {
        self.fileURL = fileURL
        self.displayName = displayName
        self.value = value
        self.line = line
        self.isManaged = isManaged
        self.isProcessEnvironment = isProcessEnvironment
        self.isEnabled = isEnabled
        self.isExportedToPath = isExportedToPath
        id = "\(fileURL?.path ?? "process"):\(line ?? 0):\(isEnabled):\(isExportedToPath)"
    }
}

struct EnvironmentVariable: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let effectiveValue: String
    let sources: [EnvironmentVariableSource]
    let managedByApp: Bool
    let variableType: EnvironmentVariableType
    let status: EnvironmentVariableStatus

    var sourceSummary: String {
        let fileSources = sources.filter { !$0.isProcessEnvironment }
        if fileSources.count > 1 { return "\(fileSources.count) 个来源" }
        return fileSources.first?.displayName ?? sources.first?.displayName ?? "当前 App"
    }
}

struct EnvironmentPathEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    var path: String
    var exists: Bool

    nonisolated init(id: UUID = UUID(), path: String, exists: Bool) {
        self.id = id
        self.path = path
        self.exists = exists
    }
}

struct EnvironmentScanIssue: Identifiable, Hashable, Sendable {
    var id: URL { fileURL }
    let fileURL: URL
    let message: String
}

enum EnvironmentServiceError: LocalizedError {
    case invalidImport(Int)
    case invalidVariableName
    case unsupportedEncoding(URL)
    case invalidConfiguration(URL)
    case sourceNotFound
    case duplicatePath
    case readOnlySource
    case disabledSource
    case changedSource
    case unsafeConfiguration(URL)

    var errorDescription: String? {
        switch self {
        case .invalidImport(let line): "第 \(line) 行没有有效的变量声明，或变量名重复、引号不完整。"
        case .invalidVariableName: "变量名称只能包含字母、数字和下划线，且不能以数字开头。"
        case let .unsupportedEncoding(url): "无法读取 \(url.lastPathComponent)：仅支持 UTF-8 Shell 配置文件。"
        case let .invalidConfiguration(url): "写入 \(url.lastPathComponent) 后校验失败，原文件未被修改。"
        case .sourceNotFound: "找不到该环境变量的配置来源。"
        case .duplicatePath: "这个目录已经存在于 PATH 中。"
        case .readOnlySource: "当前 App 环境仅供查看，不能修改、禁用或删除。"
        case .disabledSource: "请先启用该变量，再进行编辑。"
        case .changedSource: "变量定义或来源已经变化，本次没有写入。请重新加载，核对最新定义后再保存。"
        case let .unsafeConfiguration(url): "拒绝修改 \(url.path)：只允许操作用户 Home 内的受支持 Shell 配置文件。"
        }
    }
}

enum EnvironmentSourceFilter: Hashable, Identifiable, Sendable {
    case all
    case process
    case file(URL)

    var id: String {
        switch self {
        case .all: "all"
        case .process: "process"
        case let .file(url): url.standardizedFileURL.path
        }
    }

    var title: String {
        switch self {
        case .all: "全部来源"
        case .process: "当前 App"
        case let .file(url): "~/\(url.lastPathComponent)"
        }
    }
}

nonisolated enum EnvironmentBatchChange: Sendable { case enable, disable, delete }

nonisolated struct EnvironmentBatchDefinition: Hashable, Sendable {
    let name: String
    let file: URL?
}

/// Mirrors the service's scan order. A later file overrides the chosen file in the app's environment.
nonisolated struct EnvironmentWritePreview: Equatable, Sendable {
    let target: URL
    let definitions: [EnvironmentVariableSource]
    let effectiveFile: URL

    var targetLabel: String { "~/" + target.lastPathComponent }
    var willBeOverridden: Bool { target != effectiveFile }
    var replacedCount: Int { definitions.filter { $0.fileURL == target && $0.isEnabled }.count }
    var consequence: String {
        let change = replacedCount == 0 ? "新增一条定义" : replacedCount == 1 ? "替换已有定义" : "合并并替换同文件内 \(replacedCount) 条已启用定义"
        if willBeOverridden { return "\(change)。寸空间中将由 ~/\(effectiveFile.lastPathComponent) 的后续定义覆盖。" }
        let earlier = Set(definitions.filter { $0.isEnabled && $0.fileURL != target }.map(\.displayName)).sorted()
        if !earlier.isEmpty { return "\(change)。此定义将覆盖 \(earlier.joined(separator: "、")) 的定义。" }
        return "\(change)。保存后更新寸空间配置，已打开的终端需手动重载。"
    }
}
