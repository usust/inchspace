import SwiftUI
import UniformTypeIdentifiers

enum ToolSection: String, CaseIterable, Identifiable {
    case development, files, connections, system, productivity

    var id: Self { self }

    var title: String {
        switch self {
        case .development: "开发与运行"
        case .files: "文件与归档"
        case .connections: "连接与设备"
        case .system: "系统维护"
        case .productivity: "效率"
        }
    }

    var destinations: [SidebarDestination] {
        switch self {
        case .development: [.terminal, .runner, .pythonEnvironments, .environmentVariables, .codexChats]
        case .files: [.remoteFiles, .fileSync, .autoArchive, .archiveCleaner]
        case .connections: [.servers, .developer, .portManager, .hotspot]
        case .system: [.appLanguage, .appRepair, .sleepConfiguration]
        case .productivity: [.screenTranslation]
        }
    }
}

enum SidebarDestination: String, CaseIterable, Identifiable, Codable, Transferable, Sendable {
    case overview, workspace, aiChat
    case terminal, runner, pythonEnvironments, environmentVariables, codexChats
    case servers, remoteFiles, fileSync, autoArchive, archiveCleaner
    case developer, portManager, hotspot, appLanguage, appRepair, sleepConfiguration
    case screenTranslation

    var id: Self { self }
    static let workspaceItems: [Self] = [.overview, .workspace, .aiChat]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "vip.lylab.inchspace.tool", conformingTo: .json))
            .visibility(.ownProcess)
    }

    var section: ToolSection? {
        ToolSection.allCases.first { $0.destinations.contains(self) }
    }

    var title: String {
        switch self {
        case .overview: "总览"
        case .workspace: "启动台"
        case .aiChat: "AI 对话"
        case .terminal: "终端"
        case .runner: "运行中心"
        case .pythonEnvironments: "Python 环境"
        case .environmentVariables: "环境变量"
        case .codexChats: "Codex 对话"
        case .servers: "服务器"
        case .remoteFiles: "远程文件"
        case .fileSync: "文件同步"
        case .autoArchive: "自动归档"
        case .archiveCleaner: "压缩包清理"
        case .developer: "Hosts 管理"
        case .portManager: "端口管理"
        case .hotspot: "热点助手"
        case .appLanguage: "应用语言"
        case .appRepair: "应用修复"
        case .sleepConfiguration: "睡眠配置"
        case .screenTranslation: "截图翻译"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "rectangle.3.group"
        case .workspace: "square.grid.3x3"
        case .aiChat: "sparkles"
        case .terminal: "apple.terminal"
        case .runner: "play.square.stack"
        case .pythonEnvironments: "shippingbox"
        case .environmentVariables: "curlybraces"
        case .codexChats: "bubble.left.and.bubble.right"
        case .servers: "server.rack"
        case .remoteFiles: "folder"
        case .fileSync: "arrow.triangle.2.circlepath"
        case .autoArchive: "archivebox"
        case .archiveCleaner: "doc.zipper"
        case .developer: "point.3.connected.trianglepath.dotted"
        case .portManager: "network"
        case .hotspot: "personalhotspot"
        case .appLanguage: "character.bubble"
        case .appRepair: "wrench.and.screwdriver"
        case .sleepConfiguration: "moon.zzz"
        case .screenTranslation: "translate"
        }
    }

    var summary: String {
        switch self {
        case .overview: "查看收藏、工具与资源"
        case .workspace: "快速打开收藏的应用、目录与网站"
        case .aiChat: "使用本地或云端模型连续问答，管理聊天记录"
        case .terminal: "本地 Shell 与 SSH 会话"
        case .runner: "管理命令任务与后台服务"
        case .pythonEnvironments: "创建环境与管理依赖包"
        case .environmentVariables: "编辑 Shell 变量与 PATH"
        case .codexChats: "查看和删除本机 Codex 对话"
        case .servers: "管理主机、凭据与 Xen 集群"
        case .remoteFiles: "浏览目录与传输文件"
        case .fileSync: "同步本机与服务器目录"
        case .autoArchive: "按规则整理文件与目录"
        case .archiveCleaner: "移除 ZIP 中的 macOS 元数据文件"
        case .developer: "编辑本机域名与 IP 映射"
        case .portManager: "查看监听端口与占用进程"
        case .hotspot: "通过 Mac 的 Wi-Fi 热点共享上网连接"
        case .appLanguage: "为单个应用指定语言"
        case .appRepair: "检查与修复应用启动问题"
        case .sleepConfiguration: "调整电池与外接电源的睡眠时间"
        case .screenTranslation: "将截图或选中的英文翻译成简体中文"
        }
    }

    private var aliases: String {
        switch self {
        case .developer: "开发工具 DNS hosts"
        case .appRepair: "quarantine 签名 隔离"
        case .servers: "SSH Xen 虚拟机 集群"
        case .remoteFiles: "SFTP 下载 上传"
        case .fileSync: "rsync 同步任务"
        case .pythonEnvironments: "venv pip python3"
        case .terminal: "terminal zsh 命令行 控制台 AI"
        case .aiChat: "AI 聊天 对话 问答 会话 chat chatbot Ollama OpenAI ChatGPT DeepSeek 大模型"
        case .codexChats: "会话 历史记录 归档 chat thread session"
        case .portManager: "TCP UDP port"
        case .hotspot: "互联网共享 网络共享 无线 WiFi 访客 上网 Internet Sharing hotspot"
        case .runner: "launchd Homebrew 任务"
        case .workspace: "Launchpad Apps 应用收藏 应用程序 qidongtai qdt 快捷方式 网页 文件夹"
        case .autoArchive: "archive 分类 整理文件夹"
        case .archiveCleaner: "隐藏文件 .DS_Store .Store __MACOSX AppleDouble"
        case .screenTranslation: "划词翻译 选中翻译 屏幕取词 截屏 图片 OCR translate screenshot"
        default: ""
        }
    }

    func matches(_ query: String) -> Bool {
        let text = [title, summary, rawValue, section?.title ?? "", aliases].joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
    }
}

struct PinnedTools: RawRepresentable {
    static let storageKey = "navigation.pinnedTools"
    private(set) var destinations: [SidebarDestination] = []

    init() {}

    init(rawValue: String) {
        for id in rawValue.split(separator: ",") {
            if let tool = SidebarDestination(rawValue: String(id)) { pin(tool) }
        }
    }

    var rawValue: String {
        destinations.map(\.rawValue).joined(separator: ",")
    }

    mutating func pin(_ tool: SidebarDestination) {
        guard tool.section != nil, !destinations.contains(tool) else { return }
        destinations.append(tool)
    }

    mutating func move(from offsets: IndexSet, to index: Int) {
        destinations.move(fromOffsets: offsets, toOffset: index)
    }

    mutating func unpin(_ tool: SidebarDestination) {
        destinations.removeAll { $0 == tool }
    }

    mutating func toggle(_ tool: SidebarDestination) {
        if destinations.contains(tool) { unpin(tool) } else { pin(tool) }
    }
}

struct OpenDestinationAction {
    var selection: Binding<SidebarDestination?> = .constant(nil)

    func callAsFunction(_ destination: SidebarDestination) {
        selection.wrappedValue = destination
    }
}

struct RecentTools: RawRepresentable {
    static let storageKey = "navigation.recentTools"
    private(set) var destinations: [SidebarDestination] = []

    init() {}

    init(rawValue: String) {
        for id in rawValue.split(separator: ",").reversed() {
            if let tool = SidebarDestination(rawValue: String(id)) { record(tool) }
        }
    }

    var rawValue: String { destinations.map(\.rawValue).joined(separator: ",") }

    mutating func record(_ destination: SidebarDestination) {
        guard destination.section != nil else { return }
        destinations.removeAll { $0 == destination }
        destinations.insert(destination, at: 0)
        destinations = Array(destinations.prefix(6))
    }
}

extension EnvironmentValues {
    @Entry var openDestination = OpenDestinationAction()
}
