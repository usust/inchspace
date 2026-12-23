import SwiftUI

/// An ephemeral cross-window request. Submitted only after the workspace's draft check passes.
@Observable final class PetSettingsRequest {
    static let shared = PetSettingsRequest()
    var query: String?
}

@Observable final class ToolSettingsRequest {
    enum Action { case overviewLayout, runnerHistory, runnerDashboard }
    static let shared = ToolSettingsRequest()
    var action: Action?
}

struct SettingsSearchEntry: Identifiable {
    var tab: SettingsTab?
    var page: SidebarDestination?
    var anchor = ""
    var title: String
    var terms = ""
    var hint: String?
    var petQuery: String?
    var action: ToolSettingsRequest.Action?
    var toolboxMode: DeveloperToolbox.Mode?
    var target: WorkspaceEntry.Target? {
        if let toolboxMode { return .toolboxMode(toolboxMode) }
        return page.map(WorkspaceEntry.Target.tool)
    }
    var id: String { (tab?.rawValue ?? page?.rawValue ?? "") + "." + title }
    var symbol: String { tab?.symbol ?? page?.systemImage ?? "gearshape" }

    static let entries: [Self] = [
        .init(tab: .general, anchor: "shortcuts", title: "全局快捷键", terms: "截图翻译 划词翻译 全局唤起 直达启动台"),
        .init(tab: .general, anchor: "tools", title: "工具快捷键", terms: "快捷键 密码库快速查询 Bitwarden 浮窗 全局搜索 录制 自定义 热键"),
        .init(tab: .general, anchor: "window", title: "窗口与驻留", terms: "显示 Dock 图标 显示菜单栏图标 窗口位置 自动最小化 后台运行"),
        .init(tab: .general, anchor: "layout", title: "启动台分页布局", terms: "每页行数 每行列数 网格"),
        .init(tab: .terminal, anchor: "appearance", title: "终端外观", terms: "主题 字体 字号 大小 行高 光标 闪烁 Shell Prompt 背景 颜色"),
        .init(tab: .terminal, anchor: "session", title: "终端会话", terms: "默认 Shell 启动目录 自定义目录 干净启动 分屏继承当前目录 回滚缓冲区 回滚行数"),
        .init(tab: .terminal, anchor: "interaction", title: "终端交互", terms: "自动重新连接远程终端 自动重连 选择后自动复制 关闭运行中终端前确认"),
        .init(tab: .ai, anchor: "assistantPermissions", title: "智能助手权限", terms: "自动管理 每次询问 授权 工具 分享 撤销 AI 对话"),
        .init(tab: .ai, anchor: "providers", title: "AI 服务与模型", terms: "新增提供商 详情 模型 ID 服务类型 OpenAI Ollama DeepSeek API Key 密钥 Base URL 服务器地址"),
        .init(tab: .ai, anchor: "safety", title: "上下文与安全", terms: "终端上下文 最近输出 敏感信息遮盖 命令授权 命令执行"),
        .init(tab: .backup, anchor: "backup", title: "数据与备份", terms: "导入 导出 配置备份 选择模块 恢复 启动台 本机 布局 工具偏好 备份对比 对比两份备份 备份差异 比较备份"),
        .init(tab: .updates, anchor: "updates", title: "关于和软件更新", terms: "检查更新 自动检查更新 当前版本 在线更新 Xen 集群支持范围"),
        .init(page: .bitwarden, title: "密码库解锁设置", terms: "在此 Mac 自动解锁 锁屏或睡眠时锁定 闲置后锁定 主密码 钥匙串", hint: "打开密码库页 · 页头的解锁设置"),
        .init(page: .runner, title: "运行历史", terms: "任务运行与历史 保留输出 比较 耗时 按任务排查失败 失败排查 启动失败 运行失败", hint: "打开运行历史 · 选择任务可设置保留输出", action: .runnerHistory),
        .init(page: .runner, title: "任务搜索", terms: "搜索任务 任务状态 任务分组", hint: "打开命令任务页 · 按名称、分组或端口筛选", action: .runnerDashboard),
        .init(page: .runner, title: "绑定 Python 环境", terms: "解释器 虚拟环境", hint: "打开命令任务页 · 选择任务后编辑", action: .runnerDashboard),
        .init(page: .overview, title: "自定义总览", terms: "总览显示选项 模块顺序 显示 隐藏 固定项目", hint: "调整总览模块的顺序和可见性", action: .overviewLayout),
        .init(page: .fileSync, title: "同步版本保护", terms: "保留 恢复 覆盖或删除前保护本地文件 本地历史版本 监听", hint: "打开文件同步页 · 选择任务后查看历史版本"),
        .init(page: .autoArchive, title: "归档排除规则", terms: "持续监视 排除目录 永不整理此文件夹 文件名 大小 文件类型", hint: "打开自动归档页 · 选择目录后打开排除规则"),
        .init(page: .autoArchive, title: "核对整批撤销", terms: "撤销整批 归档撤销 整理记录", hint: "打开自动归档页 · 在检查器的整理记录中核对"),
        .init(page: .environmentVariables, title: "查看引用关系", terms: "变量引用 引用链 环境变量依赖", hint: "打开环境变量页 · 选择单个变量后打开变量操作")
    ]

    static func matches(_ text: String) -> [Self] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var result = entries.filter { entry in
            let context = [entry.tab?.title ?? entry.page?.title ?? "", entry.title, entry.terms].joined(separator: " ")
            return words.allSatisfy { context.localizedCaseInsensitiveContains($0) }
        }
        let lowercased = words.map { $0.lowercased() }
        let modes = DeveloperToolbox.Mode.allCases.compactMap { mode in
            mode.searchScore(words: lowercased).map { (mode: mode, score: $0) }
        }.sorted { $0.score > $1.score }
        for match in modes {
            let hint = switch match.mode {
            case .url: "在 URL 编码页点「核对网址参数…」"
            case .time: "在时间戳页点「时间间隔核对…」或「跨时区排期…」"
            default: "打开开发工具箱"
            }
            result.append(.init(page: .toolbox, title: match.mode.navigationTitle, hint: hint, toolboxMode: match.mode))
        }
        let pet = PetAlertSettings.search(query)
        if pet.mail || !pet.kinds.isEmpty || !PetSettingsSection.matches(query).isEmpty {
            result.append(.init(page: .desktopPet, title: "桌面宠物 · \(query)", petQuery: query))
        }
        for page in SidebarDestination.allCases where page.matches(query) {
            // An exact page name should open the page, even if a setting there also matches.
            if page.title.localizedCaseInsensitiveCompare(query) == .orderedSame {
                result.insert(.init(page: page, title: page.title), at: 0)
            } else if !result.contains(where: { $0.page == page }) {
                result.append(.init(page: page, title: page.title))
            }
        }
        // The generated pet label includes the query itself. It shouldn't outrank an exact
        // alias such as HEX just because an artist's name contains those three letters.
        func priority(_ entry: Self) -> Int {
            if entry.petQuery != nil { return 1 }
            if entry.title.localizedCaseInsensitiveContains(query) { return 3 }
            if let mode = entry.toolboxMode { return (mode.searchScore(words: lowercased) ?? 0) >= 350 ? 2 : 0 }
            return entry.page?.hasExactAlias(query) == true ? 2 : 0
        }
        return result.sorted { priority($0) > priority($1) }
    }
}

struct SettingsSearchSelection {
    private var id: String?

    func selected(in results: [SettingsSearchEntry]) -> SettingsSearchEntry? {
        results.first { $0.id == id } ?? results.first
    }

    mutating func move(_ step: Int, in results: [SettingsSearchEntry]) -> Bool {
        guard !results.isEmpty else { return false }
        let index = results.firstIndex { $0.id == id } ?? 0
        id = results[min(max(0, index + step), results.count - 1)].id
        return true
    }
}

struct SettingsSearchResults: View {
    let results: [SettingsSearchEntry]
    let selectedID: String?
    let open: (SettingsSearchEntry) -> Void
    var body: some View {
        ScrollViewReader { proxy in
            content.onChange(of: selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private var content: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if results.isEmpty {
                    ContentUnavailableView("找不到相关设置", systemImage: "magnifyingglass", description: Text("试试其他关键词，或按 Esc 返回设置。"))
                }
                ForEach(results) { result in
                    Button { open(result) } label: {
                        HStack(spacing: 12) {
                            AppIconTile(symbol: result.symbol, size: 24)
                            Text(result.title).fontWeight(.medium).lineLimit(1)
                            Spacer()
                            Text(result.hint ?? result.tab?.title ?? "打开工具").font(.callout).foregroundStyle(.secondary)
                            Image(systemName: result.tab != nil ? "chevron.right" : "arrow.up.forward").foregroundStyle(.secondary)
                        }.padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
                    }.buttonStyle(AppCardButtonStyle())
                        .background(Color.accentColor.opacity(result.id == selectedID ? 0.13 : 0), in: .rect(cornerRadius: 8))
                        .accessibilityAddTraits(result.id == selectedID ? .isSelected : [])
                }
            }.padding(12)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor))
    }
}
