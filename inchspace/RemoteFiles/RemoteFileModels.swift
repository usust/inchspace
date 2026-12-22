import Foundation
import UniformTypeIdentifiers

nonisolated enum FileItemKind: String, Codable, Sendable {
    case file, directory, symbolicLink
}

nonisolated struct FilePaneDrag: Codable, Sendable {
    private let generation: UUID
    private let paths: Set<String>

    init(item: FileItem, selection: Set<String>, generation: UUID) {
        self.generation = generation
        paths = selection.contains(item.id) ? selection : [item.id]
    }

    func selectedPaths(for current: UUID) -> Set<String> {
        generation == current ? paths : []
    }
}

nonisolated struct FileItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    var name: String
    var path: String
    var kind: FileItemKind
    var size: Int64
    var modifiedAt: Date?
    var permissions: String?
    var linkTarget: String?

    var symbol: String {
        if kind == .directory { return "folder.fill" }
        if kind == .symbolicLink { return "link" }
        let ext = (name as NSString).pathExtension.lowercased()
        if ["dmg", "iso", "img", "sparseimage", "sparsebundle"].contains(ext) { return "externaldrive" }
        if ["zip", "tar", "gz", "bz2", "xz", "zst", "rar", "7z", "tgz"].contains(ext) { return "doc.zipper" }
        if ["swift", "py", "rs", "go", "js", "ts", "tsx", "jsx", "c", "cpp", "h", "java", "rb", "sh", "zsh", "json", "yaml", "yml", "html", "css"].contains(ext) { return "chevron.left.forwardslash.chevron.right" }
        if ["csv", "tsv", "xlsx", "xls", "numbers", "ods"].contains(ext) { return "tablecells" }
        if ["ppt", "pptx", "key", "odp"].contains(ext) { return "rectangle.on.rectangle" }
        guard let type = UTType(filenameExtension: ext) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "music.note" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .sourceCode) { return "chevron.left.forwardslash.chevron.right" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    init(name: String, path: String, kind: FileItemKind, size: Int64 = 0, modifiedAt: Date? = nil, permissions: String? = nil, linkTarget: String? = nil) {
        id = path
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
        self.permissions = permissions
        self.linkTarget = linkTarget
    }
}

enum RemoteConnectionState: Equatable {
    case disconnected, connecting, connected, failed(String)

    var title: String {
        switch self {
        case .disconnected: "未连接"
        case .connecting: "正在连接…"
        case .connected: "已连接"
        case .failed(let reason): reason
        }
    }
}

struct PendingHostTrust: Identifiable, Sendable {
    let id = UUID()
    let host: String
    let algorithm: String
    let fingerprint: String
    let keyLine: String
    let changed: Bool
}

nonisolated enum TransferDirection: String, Codable, Sendable {
    case upload, download
    var symbol: String { self == .upload ? "arrow.up" : "arrow.down" }
}

enum TransferState: String, Sendable {
    case waiting, transferring, paused, completed, failed, cancelled
    var title: String {
        switch self {
        case .waiting: "等待中"
        case .transferring: "传输中"
        case .paused: "已暂停"
        case .completed: "已完成"
        case .failed: "失败"
        case .cancelled: "已取消"
        }
    }
}

struct FileTransfer: Identifiable, Sendable {
    let id: UUID
    let direction: TransferDirection
    let source: String
    let destination: String
    let filename: String
    var totalBytes: Int64
    var transferredBytes: Int64
    var bytesPerSecond: Double
    var state: TransferState
    var error: String?
    var warning: String?
    // Retrying preserves the queue row, while a cancellation approval belongs to one attempt.
    var attemptID = UUID()
    var connectionGeneration: UUID?
    var serverName: String? = nil
    var isDirectory = false
    var isPublishing = false
    var isResumable = false
    var hasPartialData = false
    var awaitingConnection = false
    var requiresDirectoryConfirmation = false

    var canPause: Bool { isResumable && !isPublishing && (state == .waiting || state == .transferring) }
    var canResume: Bool { isResumable && !awaitingConnection && state == .paused }
    var canCancel: Bool { state == .waiting || state == .paused || (state == .transferring && !isPublishing) }
    var hasByteProgress: Bool { totalBytes > 0 && !(direction == .upload && isDirectory) }

    var progress: Double {
        if state == .completed { return 1 }
        return totalBytes > 0 ? min(1, Double(transferredBytes) / Double(totalBytes)) : 0
    }
    var eta: TimeInterval? {
        guard state == .transferring, bytesPerSecond > 1024, totalBytes > transferredBytes else { return nil }
        return Double(totalBytes - transferredBytes) / bytesPerSecond
    }
}

enum TransferConflictChoice: String, CaseIterable, Identifiable {
    case cancel, keepBoth, replace
    var id: String { rawValue }
}

struct PendingTransferConflict: Identifiable {
    let id = UUID()
    var batchID = UUID()
    let direction: TransferDirection
    let item: FileItem
    let destination: String
    let existingSize: Int64
    var existing: FileItem?
    var isReserved = false
    var uploadContents: Data? = nil
    var opensFile = false
}

struct FileNamePrompt: Identifiable {
    enum Kind: Equatable { case createDirectory, rename }
    let id = UUID()
    let kind: Kind
    let isLocal: Bool
    let item: FileItem?
    var name: String

    var validationError: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "名称不能为空。" }
        if name != trimmed { return "请移除名称首尾的空白字符。" }
        if name == "." || name == ".." { return "不能用 . 或 .. 作为名称。" }
        if name.contains("/") || name.contains(where: \.isNewline) || name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
            return "名称不能包含 /、换行或控制字符。"
        }
        if isLocal, name.utf16.count > 255 { return "本地名称过长，请缩短后重试。" }
        if !isLocal, name.utf8.count > 255 { return "远程名称过长，请缩短至 255 个 UTF-8 字节以内。" }
        return nil
    }

    var notice: String? {
        if name == ".DS_Store" { return "访达会使用这个隐藏文件名保存目录设置。" }
        if name.hasPrefix(".") { return "名称以点开头。关闭“显示隐藏文件”后，这个项目会被隐藏。" }
        if isLocal && name.contains(":") { return "访达会将名称中的冒号显示为 /。" }
        return nil
    }
}

enum RemoteFileError: LocalizedError {
    case noServer, hostNotTrusted(PendingHostTrust), hostKeyChanged(PendingHostTrust)
    case authenticationFailed, timeout, permissionDenied, processFailed(String), invalidListing
    case destinationChanged, invalidPath

    var errorDescription: String? {
        switch self {
        case .noServer: "请先选择服务器。"
        case .hostNotTrusted: "无法验证服务器身份。"
        case .hostKeyChanged: "服务器 Host Key 与已信任的记录不匹配。"
        case .authenticationFailed: "认证失败，请检查服务器凭据。"
        case .timeout: "连接超时，请检查网络和服务器地址。"
        case .permissionDenied: "没有权限执行此操作。"
        case .processFailed(let message): message
        case .invalidListing: "无法解析服务器返回的目录信息。"
        case .destinationChanged: "目标已存在或已更改。请刷新目录并重新选择如何处理同名项目。"
        case .invalidPath: "SFTP 路径不能为空，也不能包含换行符或空字符。"
        }
    }
}
