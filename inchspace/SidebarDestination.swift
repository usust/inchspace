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
        case .development: [.projects, .terminal, .runner, .toolbox, .pythonEnvironments, .environmentVariables, .radixCalculator, .codexChats]
        case .files: [.remoteFiles, .fileSync, .directoryComparison, .pdfPageSizes, .fileEncoding, .autoArchive, .archiveCleaner]
        case .connections: [.servers, .macLink, .networkHealth, .developer, .portManager, .hotspot]
        case .system: [.appLanguage, .appRepair, .sleepConfiguration]
        case .productivity: [.screenTranslation, .qrCodeReader, .imageMetadata, .workdays, .transferEstimate, .desktopPet, .bitwarden]
        }
    }
}

enum SidebarDestination: String, CaseIterable, Identifiable, Codable, Transferable, Sendable {
    case overview, workspace, aiChat
    case projects, terminal, runner, toolbox, pythonEnvironments, environmentVariables, radixCalculator, codexChats
    case servers, macLink, remoteFiles, fileSync, directoryComparison, pdfPageSizes, fileEncoding, autoArchive, archiveCleaner
    case developer, portManager, hotspot, networkHealth, appLanguage, appRepair, sleepConfiguration
    case screenTranslation, qrCodeReader, imageMetadata, workdays, transferEstimate, desktopPet, bitwarden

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
        case .projects: "项目工作区"
        case .toolbox: "开发工具箱"
        case .terminal: "终端"
        case .runner: "运行中心"
        case .pythonEnvironments: "Python 环境"
        case .environmentVariables: "环境变量"
        case .radixCalculator: "进制计算器"
        case .codexChats: "Codex 对话"
        case .servers: "服务器"
        case .macLink: "Mac 互联"
        case .remoteFiles: "远程文件"
        case .fileSync: "文件同步"
        case .directoryComparison: "本机目录对比"
        case .pdfPageSizes: "PDF 页面尺寸检查"
        case .fileEncoding: "文本文件编码检查"
        case .autoArchive: "自动归档"
        case .archiveCleaner: "压缩包清理"
        case .developer: "Hosts 管理"
        case .portManager: "端口管理"
        case .hotspot: "热点助手"
        case .networkHealth: "网络状态"
        case .appLanguage: "应用语言"
        case .appRepair: "应用修复"
        case .sleepConfiguration: "睡眠配置"
        case .screenTranslation: "截图翻译"
        case .qrCodeReader: "图片二维码读取器"
        case .imageMetadata: "图片元数据检查"
        case .workdays: "工作日计算器"
        case .transferEstimate: "传输用时估算"
        case .desktopPet: "桌面宠物"
        case .bitwarden: "Bitwarden"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "rectangle.3.group"
        case .workspace: "square.grid.3x3"
        case .aiChat: "sparkles"
        case .projects: "folder.badge.gearshape"
        case .toolbox: "hammer.fill"
        case .terminal: "apple.terminal"
        case .runner: "play.square.stack"
        case .pythonEnvironments: "shippingbox"
        case .environmentVariables: "curlybraces"
        case .radixCalculator: "plus.forwardslash.minus"
        case .codexChats: "bubble.left.and.bubble.right"
        case .servers: "server.rack"
        case .macLink: "desktopcomputer.and.macbook"
        case .remoteFiles: "folder"
        case .fileSync: "arrow.triangle.2.circlepath"
        case .directoryComparison: "rectangle.split.2x1"
        case .pdfPageSizes: "doc.viewfinder"
        case .fileEncoding: "doc.text.magnifyingglass"
        case .autoArchive: "archivebox"
        case .archiveCleaner: "doc.zipper"
        case .developer: "point.3.connected.trianglepath.dotted"
        case .portManager: "network"
        case .hotspot: "personalhotspot"
        case .networkHealth: "waveform.path.ecg"
        case .appLanguage: "character.bubble"
        case .appRepair: "wrench.and.screwdriver"
        case .sleepConfiguration: "moon.zzz"
        case .screenTranslation: "translate"
        case .qrCodeReader: "qrcode.viewfinder"
        case .imageMetadata: "photo.badge.magnifyingglass"
        case .workdays: "calendar.badge.checkmark"
        case .transferEstimate: "gauge.with.dots.needle.67percent"
        case .desktopPet: "pawprint.fill"
        case .bitwarden: "lock.shield.fill"
        }
    }

    var summary: String {
        switch self {
        case .overview: "查看收藏、工具与资源"
        case .workspace: "快速打开收藏的应用、目录与网站"
        case .aiChat: "使用本地或云端模型连续问答，管理聊天记录"
        case .projects: "集中查看关联资源，按项目启停命令任务与 Docker 容器"
        case .toolbox: "文本对比、文本检查、列表运算、配色检查、表格转 JSON、逐行 JSON、JSON 格式化、时间戳、时间间隔核对、跨时区排期、Cron 预览、URL 编码与网址参数核对"
        case .terminal: "本地 Shell 与 SSH 会话，查找已打开的标签页"
        case .runner: "管理命令任务与后台服务"
        case .pythonEnvironments: "创建环境与管理依赖包"
        case .environmentVariables: "编辑 Shell 变量与 PATH，查看变量引用关系"
        case .radixCalculator: "进制转换、位运算与二进制类型推测"
        case .codexChats: "按工作目录浏览、查找和删除本机 Codex 对话"
        case .servers: "管理主机、凭据与 Xen 集群"
        case .macLink: "自动发现同一 iCloud 云盘中的 Mac，互传文件和远程协助"
        case .remoteFiles: "浏览目录与传输文件"
        case .fileSync: "从服务器同步到 Mac"
        case .directoryComparison: "只读对比两个文件夹的目录结构、文件大小和修改时间"
        case .pdfPageSizes: "检查 PDF 纸张尺寸和方向，找出裁切页与混合规格"
        case .fileEncoding: "检查本机文件的字节顺序标记、UTF-8 格式和零字节，定位无效序列"
        case .autoArchive: "按规则整理文件与目录"
        case .archiveCleaner: "移除 ZIP 中的 macOS 元数据文件"
        case .developer: "编辑本机域名与 IP 映射"
        case .portManager: "查看监听端口与占用进程"
        case .hotspot: "通过 Mac 的 Wi-Fi 热点共享上网连接"
        case .networkHealth: "检测内网、公网与外网的连接和延迟，查看异常与恢复记录"
        case .appLanguage: "按语言查找应用，为单个或多个应用指定语言"
        case .appRepair: "检查与修复应用启动问题"
        case .sleepConfiguration: "临时保持唤醒，设置系统睡眠、屏幕休眠和屏保启动时间"
        case .screenTranslation: "将截图或选中的英文翻译成简体中文"
        case .qrCodeReader: "在本机识别图片中的二维码，按位置查看和复制文字"
        case .imageMetadata: "分享图片前，在本机检查定位、时间、设备、署名和注释等标记"
        case .workdays: "按每周休息日和调休规则统计工作日、推算日期，不自动套用法定节假日"
        case .transferEstimate: "按数据大小和有效速率估算用时，或按目标时长计算所需速率"
        case .desktopPet: "用宠物气泡处理新邮件、下载、截图和剪贴板内容"
        case .bitwarden: "在本机搜索登录项、查看和复制密码"
        }
    }

    private var aliases: String {
        switch self {
        case .projects: "project 工作空间 项目启动 启动项目 停止项目 关闭项目 Docker 容器 容器管理 项目对比 项目关联对比 启动设置不同 项目资源引用 共用资源 资源关联项目"
        case .toolbox: DeveloperToolbox.Mode.allCases.flatMap(\.searchAliases).joined(separator: " ")
        case .developer: "开发工具 DNS hosts 复核重复与多地址"
        case .appRepair: "quarantine 签名 隔离"
        case .servers: "SSH Xen 虚拟机 集群"
        case .macLink: "Mac互联 我的Mac 我的设备 iCloud云盘 Apple账户 局域网 附近设备 公网访问 公网SSH 异地访问 异地互联 跨网 文件共享 文件传输 远程登录 远程协助 远程控制 私有中继 公网连接 P2P WebRTC 远程桌面 屏幕共享 访达 Finder Bonjour SMB VNC file sharing screen sharing"
        case .remoteFiles: "SFTP 下载 上传"
        case .fileSync: "rsync 同步任务 预览变更 核对全部目录 同步预览 目录核对 同步用时 同步耗时估算"
        case .directoryComparison: "文件夹对比 文件夹比较 目录比较 对比目录 对比文件夹 目录差异 文件夹差异 容量变化 文件大小变化 目录容量 按原因核对未比较项 未比较原因 跳过原因 folder directory diff compare"
        case .pdfPageSizes: "PDF页面尺寸 PDF尺寸 PDF纸张 页面大小 纸张大小 纸型 横竖混排 横向 纵向 裁切范围 A3 A4 A5 Letter Legal MediaBox CropBox page size paper"
        case .fileEncoding: "文件编码 文本编码 字符编码 编码检查 文件BOM UTF-16 UTF-32 UTF16 UTF32 ASCII 零字节 空字符 字节序标记 NUL file encoding byte order mark"
        case .pythonEnvironments: "venv pip python3"
        case .environmentVariables: "查看引用关系 变量引用 引用链 环境变量依赖 Shell PATH"
        case .radixCalculator: "程序员计算器 编程计算器 进制换算 二进制计算器 二进制转换 十六进制 十进制 八进制 小数转换 整数 补码 浮点数 字长 字节序 大端 小端 大小端 IEEE 754 IEEE754 Float16 Float32 Float64 HEX DEC OCT BIN ASCII Unicode 位移 programmer calculator binary"
        case .terminal: "terminal zsh 命令行 控制台 AI 查找标签页 搜索标签页 终端标签 标签页查找 查找会话"
        case .aiChat: "AI 聊天 对话 问答 会话 chat chatbot Ollama OpenAI ChatGPT DeepSeek 大模型"
        case .codexChats: "会话 历史记录 归档 chat thread session cwd 工作目录"
        case .portManager: "TCP UDP port"
        case .hotspot: "互联网共享 网络共享 无线 WiFi 访客 上网 Internet Sharing hotspot"
        case .networkHealth: "内网 公网 外网 网络检测 网络监测 网络监控 网络延迟 网络质量 网络异常 网络诊断 网关 Ping ICMP HTTPS 延迟趋势 network latency"
        case .sleepConfiguration: "电池 外接电源 屏幕保护程序 屏保时间 screensaver screen saver 防止睡眠 防休眠 保持唤醒 caffeinate"
        case .runner: "launchd Homebrew 任务 搜索任务 任务搜索 任务状态 任务分组 运行日志 实时日志 日志搜索 上下文 错误输出 stderr 运行历史 耗时趋势 对比输出 输出对比 关联项目 按任务排查失败 失败排查 启动失败 运行失败"
        case .appLanguage: "按语言查找应用 语言代码 声明语言"
        case .workspace: "Launchpad Apps 应用收藏 应用程序 qidongtai qdt 快捷方式 网页 文件夹 已知不可用 重新定位"
        case .autoArchive: "archive 分类 整理文件夹 整理记录 核对整批 撤销整批 整批撤销 归档撤销"
        case .archiveCleaner: "隐藏文件 .DS_Store .Store __MACOSX AppleDouble"
        case .screenTranslation: "划词翻译 选中翻译 屏幕取词 截屏 图片 OCR translate screenshot"
        case .qrCodeReader: "扫码 读码 图片扫码 识别二维码 二维码识别 二维码扫描 二维码解码 读取二维码 QR QRCode reader scan code"
        case .imageMetadata: "图片元数据 照片元数据 照片隐私 图片隐私 照片定位 图片定位 EXIF GPS IPTC image metadata"
        case .workdays: "工作日 工作天数 工作日计算 休息日 调休 补班 周末 统计区间 推算日期 工作日推算 倒推工期 截止日 第几个工作日 weekdays business days workdays"
        case .transferEstimate: "传输时间 传输耗时 下载时间 上传时间 带宽估算 所需带宽 网速换算 Mbps Gbps MB/s MiB/s GiB transfer time bandwidth"
        case .desktopPet: "桌宠 二次元 美少女 动漫 猫耳 机器人 动物 精灵 喇叭 音响 扬声器 音频 蓝牙 耳机 音箱 新邮件提醒 邮件通知 Apple Mail AirPods headphones speaker Codex pet 下载完成 截图处理 剪贴板智能识别 日历会议 提醒事项 久坐提醒 电量提醒 免打扰 拖放 文件处理 番茄专注 计时 护眼 喝水 AI 等待确认 进度环 天气 快捷操作 隐私 \(PetCharacter.searchNames)"
        case .bitwarden: "密码查询 密码库 密码管理器 账号 保险库 bw password vault"
        default: ""
        }
    }

    func hasExactAlias(_ query: String) -> Bool {
        aliases.split(separator: " ").contains { $0.caseInsensitiveCompare(query) == .orderedSame }
    }

    func matches(_ query: String) -> Bool {
        let text = [title, summary, rawValue, section?.title ?? "", aliases].joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
    }
}

nonisolated struct PinnedTools: RawRepresentable {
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

    enum Movement { case first, up, down }

    /// Menus can stay open while another view changes the order.
    @discardableResult
    mutating func move(_ tool: SidebarDestination, _ movement: Movement) -> Bool {
        guard let source = destinations.firstIndex(of: tool) else { return false }
        let target = switch movement {
        case .first: 0
        case .up: source - 1
        case .down: source + 1
        }
        guard target != source, destinations.indices.contains(target) else { return false }
        destinations.remove(at: source)
        destinations.insert(tool, at: target)
        return true
    }

    /// The sidebar can show just a prefix. Only apply offsets from a still-current list.
    @discardableResult
    mutating func move(from offsets: IndexSet, to index: Int, in visible: [SidebarDestination]) -> SidebarDestination? {
        guard let first = offsets.first, let last = offsets.last,
              visible.indices.contains(first), visible.indices.contains(last), (0...visible.count).contains(index),
              destinations.starts(with: visible) else { return nil }
        destinations.move(fromOffsets: offsets, toOffset: index)
        return destinations.starts(with: visible) ? nil : visible[first]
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
