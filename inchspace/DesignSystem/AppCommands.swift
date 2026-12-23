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
    @ObservedObject private var visibility = AppVisibilityController.shared
    @ObservedObject private var translation = ScreenTranslationController.shared
    @ObservedObject private var tools = ToolShortcuts.shared

    var body: some View {
        let reference = ShortcutReference(
            global: visibility.preferences.shortcut, opensLaunchpad: visibility.preferences.shortcutOpensLaunchpad,
            globalUnavailable: visibility.requiresVisibleIcon, translation: translation.shortcuts,
            captureAvailable: translation.captureKeyAvailable, selectionAvailable: translation.selectionKeyAvailable,
            tools: tools.keys, unavailableTools: tools.unavailable
        )
        ShortcutReferencePanel(reference: reference) { dismiss() }
    }
}
