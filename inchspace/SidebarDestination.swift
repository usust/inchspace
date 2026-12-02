import SwiftUI
import UniformTypeIdentifiers

enum ToolSection: String, CaseIterable, Identifiable {
    case development, connections, system

    var id: Self { self }

    var title: String {
        switch self {
        case .development: "开发与运行"
        case .connections: "文件与连接"
        case .system: "系统维护"
        }
    }

    var destinations: [SidebarDestination] {
        switch self {
        case .development: [.terminal, .runner, .pythonEnvironments, .environmentVariables]
        case .connections: [.servers, .remoteFiles, .fileSync, .autoArchive]
        case .system: [.developer, .portManager, .appLanguage, .appRepair, .sleepConfiguration]
        }
    }
}

enum SidebarDestination: String, CaseIterable, Identifiable, Codable, Transferable, Sendable {
    case overview, workspace, catalog
    case terminal, runner, pythonEnvironments, environmentVariables
    case servers, remoteFiles, fileSync, autoArchive
    case developer, portManager, appLanguage, appRepair, sleepConfiguration
    case settings

    var id: Self { self }
    static let workspaceItems: [Self] = [.overview, .workspace, .catalog]
    static let quickTools: [Self] = [.terminal, .remoteFiles, .autoArchive]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "vip.lylab.inchspace.tool", conformingTo: .json))
            .visibility(.ownProcess)
    }

    var section: ToolSection? {
        ToolSection.allCases.first { $0.destinations.contains(self) }
    }

    var title: String {
        switch self {
        case .overview: "空间总览"
        case .workspace: "启动台"
        case .catalog: "工具目录"
        case .terminal: "终端"
        case .runner: "运行中心"
        case .pythonEnvironments: "Python 环境"
        case .environmentVariables: "环境变量"
        case .servers: "服务器"
        case .remoteFiles: "远程文件"
        case .fileSync: "文件同步"
        case .autoArchive: "自动归档"
        case .developer: "Hosts 管理"
        case .portManager: "端口管理"
        case .appLanguage: "应用语言"
        case .appRepair: "应用修复"
        case .sleepConfiguration: "睡眠配置"
        case .settings: "设置"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "rectangle.3.group"
        case .workspace: "square.grid.2x2"
        case .catalog: "square.grid.3x3"
        case .terminal: "apple.terminal"
        case .runner: "play.square.stack"
        case .pythonEnvironments: "shippingbox"
        case .environmentVariables: "curlybraces"
        case .servers: "server.rack"
        case .remoteFiles: "folder"
        case .fileSync: "arrow.triangle.2.circlepath"
        case .autoArchive: "archivebox"
        case .developer: "point.3.connected.trianglepath.dotted"
        case .portManager: "network"
        case .appLanguage: "character.bubble"
        case .appRepair: "wrench.and.screwdriver"
        case .sleepConfiguration: "moon.zzz"
        case .settings: "gearshape"
        }
    }

    var summary: String {
        switch self {
        case .overview: "查看收藏、工具与资源"
        case .workspace: "打开收藏的应用、目录与网站"
        case .catalog: "按用途浏览所有工具"
        case .terminal: "本地 Shell 与 SSH 会话"
        case .runner: "管理命令任务与后台服务"
        case .pythonEnvironments: "创建环境与管理依赖包"
        case .environmentVariables: "编辑 Shell 变量与 PATH"
        case .servers: "管理主机、凭据与 Xen 集群"
        case .remoteFiles: "浏览目录与传输文件"
        case .fileSync: "同步本机与服务器目录"
        case .autoArchive: "按规则整理文件与目录"
        case .developer: "编辑本机域名与 IP 映射"
        case .portManager: "查看监听端口与占用进程"
        case .appLanguage: "为单个应用指定语言"
        case .appRepair: "检查与修复应用启动问题"
        case .sleepConfiguration: "调整电池与外接电源的睡眠时间"
        case .settings: "窗口、快捷键、AI 与备份"
        }
    }

    var color: Color {
        switch self {
        case .terminal, .workspace, .overview, .environmentVariables: AppPalette.pine
        case .remoteFiles, .servers, .fileSync: AppPalette.blue
        case .autoArchive, .sleepConfiguration: AppPalette.ochre
        case .pythonEnvironments, .runner, .appLanguage: AppPalette.violet
        default: AppPalette.slate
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
        case .portManager: "TCP UDP port"
        case .runner: "launchd Homebrew 任务"
        case .workspace: "launchpad 快捷方式 网页 文件夹"
        case .autoArchive: "archive 分类 整理文件夹"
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

    mutating func unpin(_ tool: SidebarDestination) {
        destinations.removeAll { $0 == tool }
    }
}

struct OpenDestinationAction {
    var selection: Binding<SidebarDestination?> = .constant(nil)

    func callAsFunction(_ destination: SidebarDestination) {
        selection.wrappedValue = destination
    }
}

extension EnvironmentValues {
    @Entry var openDestination = OpenDestinationAction()
}
