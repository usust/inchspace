import SwiftUI

enum AppPageStyle { case dashboard, browser, form, workspace }

struct AppPage<Content: View>: View {
    let style: AppPageStyle
    @ViewBuilder var content: () -> Content

    init(_ style: AppPageStyle, @ViewBuilder content: @escaping () -> Content) {
        self.style = style
        self.content = content
    }

    var body: some View {
        GeometryReader { geometry in
            let margin = geometry.size.width < AppTokens.sidebarBreakpoint ? AppTokens.compactMargin : AppTokens.pageMargin
            switch style {
            case .workspace: content()
            case .browser:
                content().frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
            case .form, .dashboard:
                ScrollView {
                    VStack(alignment: .leading, spacing: AppTokens.sectionGap, content: content)
                        .padding(margin)
                        .frame(maxWidth: style == .form ? AppTokens.formWidth : AppTokens.browserWidth, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

struct AppSection<Content: View, Action: View>: View {
    let title: String
    @ViewBuilder var action: () -> Action
    @ViewBuilder var content: () -> Content

    init(_ title: String, @ViewBuilder action: @escaping () -> Action = { EmptyView() }, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.action = action
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack {
                Text(title).font(AppTokens.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                action()
            }
            content()
        }
    }
}

struct AppCard<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        content().frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.cardPadding).appSurface()
    }
}

/// The window owns the path, even while the underlying page is disabled.
struct AppToolbar: ToolbarContent {
    let destination: SidebarDestination
    let browsing: Bool
    @Environment(\.openDestination) private var open
    @Environment(\.overviewLibrary) private var library

    var body: some ToolbarContent {
        ToolbarItem(id: "workspace-title", placement: .navigation) {
            if destination == .overview && !browsing {
                Text(destination.title).font(.title2.weight(.semibold))
            } else {
                HStack(spacing: 9) {
                    Button("总览") { open(.overview) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("前往总览")
                        .accessibilityIdentifier("workspace.home")
                    Image(systemName: "chevron.forward").font(.caption.weight(.medium))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                    if browsing {
                        Text(library.wrappedValue.searchTerm.isEmpty ? "全部工具" : "搜索结果").fontWeight(.semibold)
                    } else if destination.section == nil {
                        Text(destination.title).fontWeight(.semibold)
                    } else {
                        categoryMenu
                    }
                }.font(.system(size: 15)).lineLimit(1)
            }
        }.sharedBackgroundVisibility(.hidden)
    }

    private var categoryMenu: some View {
        Menu {
            if let section = destination.section {
                ForEach(section.destinations) { tool in
                    Button(tool.title, systemImage: tool.systemImage) { open(tool) }
                }
                Divider()
            }
            Button("全部工具", systemImage: "square.grid.2x2") {
                library.wrappedValue = OverviewLibraryState(browsing: true)
            }
        } label: {
            Text(destination.section?.title ?? "工作区").fontWeight(.semibold)
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize().help("切换工具")
    }
}

struct AppMetric: View {
    let value: Int
    let unit: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(value, format: .number).font(.headline).monospacedDigit()
            Text(unit).font(.callout).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }
}

struct AppListRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let subtitle: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: AppTokens.rowGap) {
            AppIconTile(symbol: symbol, size: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if !subtitle.isEmpty { Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: AppTokens.inlineGap)
            trailing()
        }
        .frame(minHeight: AppTokens.minRowHeight).contentShape(Rectangle())
    }
}

struct AppInspector<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                Text(title).font(AppTokens.sectionTitle).accessibilityAddTraits(.isHeader)
                content()
            }.frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.cardPadding)
        }
    }
}

struct AppEditorSheet<Content: View, Footer: View>: View {
    let title: String
    let subtitle: String?
    let width: CGFloat
    let tool: SidebarDestination?
    @Environment(\.workspaceDestination) private var destination
    @ViewBuilder var content: () -> Content
    @ViewBuilder var footer: () -> Footer

    init(_ title: String, subtitle: String? = nil, width: CGFloat = AppTokens.sheetStandard,
         tool: SidebarDestination? = nil, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder footer: @escaping () -> Footer) {
        self.title = title
        self.subtitle = subtitle
        self.width = width
        self.tool = tool
        self.content = content
        self.footer = footer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppFeatureTitle(title, subtitle: subtitle, subtitleLineLimit: 1, tool: tool ?? destination)
                .padding(AppTokens.compactMargin)
            content()
            Divider()
            HStack(spacing: AppTokens.inlineGap) { Spacer(); footer() }.padding(AppTokens.compactMargin)
        }.frame(width: width)
    }
}

struct AppTrustSheet: View {
    let request: PendingHostTrust
    let confirmTitle: String
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        AppEditorSheet(request.changed ? "服务器身份已改变" : "验证服务器身份") {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                Label(request.changed ? "指纹与已保存的密钥不同。请通过可信渠道核实更换原因，确认后将更新信任记录。" : "这是首次连接。请通过可信渠道核对以下指纹后继续。", systemImage: request.changed ? "exclamationmark.triangle" : "lock.shield")
                LabeledContent("服务器", value: request.host)
                LabeledContent("算法", value: request.algorithm)
                LabeledContent("指纹") { Text(request.fingerprint).font(.callout.monospaced()).textSelection(.enabled) }
            }.padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            Button(confirmTitle, action: confirm).buttonStyle(.borderedProminent)
        }
    }
}
