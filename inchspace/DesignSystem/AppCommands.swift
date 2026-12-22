import SwiftUI

struct AppCommand: Identifiable {
    let title: String
    let key: KeyEquivalent?
    let modifiers: EventModifiers
    let action: () -> Void
    var id: String { title }

    init(_ title: String, key: KeyEquivalent? = nil, modifiers: EventModifiers = .command, action: @escaping () -> Void) {
        self.title = title
        self.key = key
        self.modifiers = modifiers
        self.action = action
    }

    fileprivate var group: Placement {
        if modifiers == .command {
            switch key?.character {
            case "n": return .newItem
            case "r", "f": return .view
            default: break
            }
        }
        if key?.character == "i", modifiers == [.command, .option] { return .view }
        return .actions
    }

    fileprivate enum Placement { case newItem, view, actions }
}

@resultBuilder
enum AppCommandBuilder {
    static func buildExpression(_ expression: AppCommand) -> [AppCommand] { [expression] }
    static func buildBlock(_ groups: [AppCommand]...) -> [AppCommand] { groups.flatMap { $0 } }
    static func buildOptional(_ group: [AppCommand]?) -> [AppCommand] { group ?? [] }
    static func buildEither(first: [AppCommand]) -> [AppCommand] { first }
    static func buildEither(second: [AppCommand]) -> [AppCommand] { second }
    static func buildArray(_ groups: [[AppCommand]]) -> [AppCommand] { groups.flatMap { $0 } }
}

struct ToolSearchContext: Equatable {
    let destination: SidebarDestination
    let libraryVisible: Bool
}

extension FocusedValues {
    @Entry var pageCommands: [AppCommand]?
    @Entry var localSearchCommand: AppCommand?
    @Entry var toolSearchContext: ToolSearchContext?
}

extension View {
    func appCommands(@AppCommandBuilder _ commands: () -> [AppCommand]) -> some View {
        focusedSceneValue(\.pageCommands, commands())
    }
}

struct ToolNavigationCommands: Commands {
    @FocusedValue(\.pageCommands) private var commands
    @FocusedValue(\.batchSelectionCommands) private var batchSelection
    @FocusedValue(\.localSearchCommand) private var localSearch
    @FocusedValue(\.toolSearchContext) private var toolSearch
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        SidebarCommands()
        CommandMenu("文件") {
            items(in: .newItem)
            Divider()
            Button("关闭窗口") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
        }
        CommandGroup(after: .sidebar) {
            Button("查找工具和资源…") { showMain(.inchspaceShowToolSearch) }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            if (toolSearch?.destination == .overview && localSearch == nil) || toolSearch?.libraryVisible == true {
                Button("搜索工具和资源") { showMain(.inchspaceShowToolSearch) }.keyboardShortcut("f")
            }
            items(in: .view)
        }
        CommandMenu("前往") {
            Button("密码库快速查询…") { BitwardenQuickPanel.shared.toggle() }
            if let toolSearch, toolSearch.destination != .terminal {
                Button("搜索工具和资源…") { showMain(.inchspaceShowToolSearch) }.keyboardShortcut("k")
                Divider()
            }
            ForEach(SidebarDestination.workspaceItems) { destination in go(destination) }
            Divider()
            ForEach(ToolSection.allCases) { section in
                Menu(section.title) { ForEach(section.destinations) { destination in go(destination) } }
            }
        }
        CommandMenu("操作") {
            if let batchSelection, toolSearch?.libraryVisible != true {
                Button("全选可见项") {
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView { editor.selectAll(nil) }
                    else { batchSelection.all() }
                }.keyboardShortcut("a")
                Button("清除选择", action: batchSelection.clear).keyboardShortcut("a", modifiers: [.command, .shift])
                ForEach(batchSelection.actions) { command in
                    Button(command.title, action: command.action)
                }
                Divider()
            }
            items(in: .actions)
        }
        CommandGroup(replacing: .help) {
            Button("键盘快捷键") { showMain(.inchspaceShowShortcuts) }
        }
    }

    private func items(in group: AppCommand.Placement) -> some View {
        let pageItems = (commands ?? []).filter { localSearch == nil || $0.key != "f" || $0.modifiers != .command }
        let available = toolSearch?.libraryVisible == true ? [] : pageItems + [localSearch].compactMap { $0 }
        return ForEach(available.filter { $0.group == group }) { command in
            Button(command.title, action: command.action).keyboardShortcut(command.key.map { KeyboardShortcut($0, modifiers: command.modifiers) })
        }
    }

    @ViewBuilder private func go(_ destination: SidebarDestination) -> some View {
        if destination == .workspace {
            Button(destination.title) { AppVisibilityController.shared.showLaunchpad() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
        } else {
            Button(destination.title) { showMain(.inchspaceGoToTool, object: destination) }
        }
    }

    private func showMain(_ name: Notification.Name, object: SidebarDestination? = nil) {
        guard !AppVisibilityController.shared.hasModalEditor, !(NSApp.keyWindow is NSSavePanel) else { return }
        if let object { AppVisibilityController.shared.prepareDestinationForNewWindow(object) }
        openWindow(id: "main")
        DispatchQueue.main.async {
            guard !AppVisibilityController.shared.hasModalEditor else { return }
            NotificationCenter.default.post(name: name, object: object)
        }
    }
}

struct ShortcutReferenceView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var preferences = AppVisibilityController.shared.preferences
    @ObservedObject private var translation = ScreenTranslationController.shared
    @ObservedObject private var tools = ToolShortcuts.shared

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            Text("键盘快捷键").font(AppTokens.pageTitle)
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    LabeledContent(preferences.shortcutOpensLaunchpad ? "全局唤起启动台" : "全局显示或隐藏窗口",
                                   value: preferences.shortcut.displayName)
                    ForEach(TranslationShortcuts.Action.allCases, id: \.self) { action in
                        LabeledContent(action.rawValue, value: translation.shortcuts[action].displayName)
                    }
                    ForEach(ToolTrigger.choices) { action in
                        if let shortcut = tools.keys[action.id] {
                            LabeledContent(action.title, value: shortcut.displayName + (tools.unavailable.contains(action.id) ? " · 已占用" : ""))
                        }
                    }
                    LabeledContent("打开启动台", value: "⇧⌘L")
                    LabeledContent("搜索工具和资源", value: "⇧⌘P")
                    LabeledContent("搜索工具和资源（终端除外）", value: "⌘K")
                    LabeledContent("选择搜索结果 / 打开 / 取消", value: "↑ ↓  /  Return  /  Esc")
                    LabeledContent("在启动台筛选收藏", value: "直接键入  /  ⌘F")
                    LabeledContent("显示或隐藏侧栏", value: "⌃⌘S")
                    LabeledContent("显示或隐藏检查器", value: "⌥⌘I")
                    LabeledContent("新建、刷新、搜索", value: "⌘N  /  ⌘R  /  ⌘F")
                    LabeledContent("全选可见项 / 清除选择", value: "⌘A  /  ⇧⌘A")
                    LabeledContent("执行所选项目 / 清除选择", value: "Return  /  Esc")
                    LabeledContent("删除所选 / 复制对象", value: "Delete  /  ⌘D")
                    LabeledContent("打开设置", value: "⌘,")
                    LabeledContent("关闭窗口", value: "⌘W")
                }.padding(.trailing, 10)
            }.frame(height: 340)
            Text("各工具可用的命令和快捷键列在菜单栏中。").font(.callout).foregroundStyle(.secondary)
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(AppTokens.pageMargin).frame(width: 480)
    }
}
