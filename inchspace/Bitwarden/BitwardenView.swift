import AppKit
import Combine
import SwiftUI

/// The workspace and chat share the app's local vault session.
struct BitwardenView: WorkspacePage {
    let inSheet: Bool
    var closePanel: (() -> Void)?
    @Bindable var store: BitwardenStore
    @Environment(\.dismiss) private var dismiss
    @State private var hostID = UUID()
    @State private var confirmLogout = false
    @State private var focusSearch = 0

    init(inSheet: Bool = false, store: BitwardenStore, closePanel: (() -> Void)? = nil) {
        self.inSheet = inSheet
        self.store = store
        self.closePanel = closePanel
    }

    var pageContent: some View {
        content
            .appWindowToolbar(.bitwarden, subtitle: subtitle) {
                if ownsHost && store.phase == .ready {
                    BitwardenUnlockOptions(store: store, showsTitle: true)
                    Button(syncTitle, systemImage: "arrow.triangle.2.circlepath", action: store.sync)
                        .help(syncTitle).disabled(store.activity != nil)
                    Button("锁定", systemImage: "lock", action: store.lock)
                        .labelStyle(.titleAndIcon).help(store.lockHelp)
                } else if ownsHost && store.phase == .locked {
                    Button("退出登录", systemImage: "rectangle.portrait.and.arrow.right") { confirmLogout = true }
                        .help("退出寸空间中的 Bitwarden 账号").disabled(store.activity != nil)
                }
                if inSheet {
                    Button("关闭", systemImage: "xmark") {
                        if ownsHost { store.clearTransientState() }
                        if let closePanel { closePanel() } else { dismiss() }
                    }
                        .keyboardShortcut(.cancelAction).help("关闭查询并保留当前解锁状态（Esc）")
                }
            }
            .frame(width: inSheet ? 720 : nil, height: inSheet ? 480 : nil)
            .bitwardenHost(store, id: hostID)
            .onAppear { if store.phase == .ready { focusSearch += 1 } }
            .onChange(of: store.hostID) { _, owner in
                if owner == hostID, store.phase == .ready { focusSearch += 1 }
            }
            .onChange(of: store.phase) { _, phase in
                if phase == .ready && ownsHost { focusSearch += 1 }
            }
            .alert("退出 Bitwarden？", isPresented: $confirmLogout) {
                Button("取消", role: .cancel) {}
                Button("退出登录", role: .destructive, action: store.logout)
            } message: { Text("下次在寸空间中查询时需要重新登录。Bitwarden 桌面应用和其他终端的登录保持不变。") }
    }

    private var ownsHost: Bool { store.hostID == nil || store.hostID == hostID }

    private var subtitle: String {
        switch store.phase {
        case .ready: store.automaticUnlock ? "已解锁 · 此 Mac 可自动解锁" : "已解锁 · 仅本次运行"
        case .locked, .paused: "密码库已锁定"
        case .signingIn: "登录密码库"
        default: "在本机查询和复制登录密码"
        }
    }

    private var syncTitle: String { store.results == nil ? "同步密码库" : "同步并刷新结果" }

    @ViewBuilder private var content: some View {
        if !ownsHost {
            AppEmptyState("正在另一窗口查询", symbol: "lock.shield", description: "切回此窗口即可继续。")
        } else if store.phase == .ready {
            AppPage(.browser) {
                VStack(spacing: AppTokens.rowGap) {
                    searchBar
                    BitwardenFeedback(store: store)
                    results
                }.padding(AppTokens.compactMargin)
            }
        } else {
            AppPage(.form) {
                BitwardenAccountView(store: store, autoFocus: true)
                    .frame(maxWidth: 540, alignment: .leading).frame(maxWidth: .infinity).padding(.top, 8)
            }
        }
    }
}

extension BitwardenStore {
    var lockHelp: String {
        automaticUnlock ? "锁定并关闭此 Mac 的自动解锁，下次需要主密码" : "锁定密码库并清除当前查询"
    }
}

struct BitwardenUnlockOptions: View {
    @Bindable var store: BitwardenStore
    var showsTitle = false

    var body: some View {
        if store.canRemember {
            Menu {
                Toggle("在此 Mac 自动解锁", isOn: Binding(get: { store.automaticUnlock }, set: store.setAutomaticUnlock))
                Text("仅在本机钥匙串保存当前会话，手动锁定会撤销授权。")
                Divider()
                Toggle("锁屏或睡眠时锁定", isOn: $store.lockOnSuspend)
                Picker("密码库闲置后锁定", selection: $store.idleMinutes) {
                    Text("从不").tag(0)
                    ForEach([5, 15, 60], id: \.self) { minutes in Text("\(minutes) 分钟").tag(minutes) }
                }
                if (store.lockOnSuspend || store.idleMinutes > 0) && store.automaticUnlock {
                    Text("返回密码库时将自动恢复有效会话。")
                }
            } label: {
                if showsTitle { Label("解锁设置", systemImage: "lock.open").labelStyle(.titleAndIcon) }
                else { Label("解锁设置", systemImage: "lock.open").labelStyle(.iconOnly) }
            }
            .menuStyle(.borderlessButton).menuIndicator(showsTitle ? .visible : .hidden).fixedSize()
            .frame(minWidth: 32, minHeight: 32).disabled(store.activity != nil)
            .help(store.automaticUnlock ? "解锁设置 · 此 Mac 已开启自动解锁" : "解锁设置 · 可开启此 Mac 自动解锁")
            .accessibilityValue(store.automaticUnlock ? "自动解锁已开启" : "自动解锁已关闭")
            .accessibilityIdentifier("bitwarden.unlockOptions")
        }
    }
}

struct BitwardenFeedback: View {
    let store: BitwardenStore

    var body: some View {
        if let activity = store.activity {
            HStack {
                ProgressView().controlSize(.small)
                Text(activity).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else if let error = store.error {
            AppBanner(error.localizedDescription, severity: .error)
        } else if let notice = store.notice {
            AppBanner(notice, severity: .success)
        }
    }
}

struct BitwardenAccountView: View {
    @Bindable var store: BitwardenStore
    var autoFocus = false
    @State private var region = Region.us
    @State private var customServer = ""
    @FocusState private var passwordFocused: Bool

    private enum Region: String, CaseIterable {
        case us = "bitwarden.com", eu = "bitwarden.eu", custom = "自托管"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
            switch store.phase {
            case .missing: installation
            case .checking: EmptyView()
            case .paused:
                Label("密码库已因闲置锁定", systemImage: "lock").font(.headline)
                Button("继续使用密码库", systemImage: "lock.open") { store.checkAccount() }
                    .buttonStyle(WorkspacePrimaryButtonStyle())
            case .unavailable:
                Button("重新检查", systemImage: "arrow.clockwise") { store.checkAccount() }
            case .signedOut: login
            case .signingIn(let config):
                BitwardenLoginView(configuration: config, finished: store.finishLogin)
                Button("取消登录", action: store.clearTransientState)
            case .locked: unlock
            case .ready: EmptyView()
            }
            BitwardenFeedback(store: store)
        }
    }

    private var installation: some View {
        VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
            Text("先安装 Bitwarden CLI").font(AppTokens.pageTitle)
            Text("寸空间通过官方命令行工具连接密码库。已安装 Bitwarden 桌面版也需要单独安装 CLI。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    Text("在终端中通过 Homebrew 安装").font(.headline)
                    Text(verbatim: "brew install bitwarden-cli").font(.body.monospaced()).textSelection(.enabled)
                }
            }
            HStack {
                Link("官方安装指南 ↗", destination: URL(string: "https://bitwarden.com/help/cli/")!)
                Spacer()
                Button("重新检测", systemImage: "arrow.clockwise") { store.checkAccount() }
                    .buttonStyle(WorkspacePrimaryButtonStyle())
            }
        }
    }

    private var login: some View {
        VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
            Text("登录 Bitwarden").font(AppTokens.pageTitle)
            Text("首次使用需在此完成官方 CLI 登录。寸空间使用独立的登录配置，不会更改其他客户端的登录状态。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("服务器", selection: $region) {
                ForEach(Region.allCases, id: \.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented)
            if region == .custom {
                TextField("自托管服务器的 HTTPS 地址", text: $customServer)
                Text("请核对服务器地址，登录信息将提交给所选服务器。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("重新检查账号") { store.checkAccount() }.buttonStyle(.link)
                Spacer()
                Button("继续登录", systemImage: "arrow.right") {
                    store.beginLogin(server: region == .custom ? customServer : "https://" + region.rawValue)
                }.buttonStyle(WorkspacePrimaryButtonStyle())
                    .disabled(region == .custom && customServer.isEmpty)
            }
        }.disabled(store.activity != nil)
    }

    private var unlock: some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                AppListRow(symbol: "lock.fill", title: store.account?.email ?? "Bitwarden", subtitle: store.account?.server ?? "") {
                    AppStatusBadge("已锁定", severity: .neutral, symbol: "lock.fill")
                }
                Divider()
                SecureField("输入 Bitwarden 主密码", text: $store.masterPassword)
                    .textFieldStyle(.roundedBorder).controlSize(.large).focused($passwordFocused)
                    .onAppear { if autoFocus { passwordFocused = true } }
                    .onSubmit(store.unlock).accessibilityIdentifier("bitwarden.masterPassword")
                VStack(alignment: .leading, spacing: 5) {
                    if store.canRemember {
                        Toggle("在此 Mac 自动解锁", isOn: Binding(get: { store.rememberOnUnlock }, set: { enabled in
                            store.rememberOnUnlock = enabled
                            if !enabled { store.setAutomaticUnlock(false) }
                        }))
                        .toggleStyle(.checkbox).font(.body.weight(.medium)).foregroundStyle(.primary)
                        .accessibilityIdentifier("bitwarden.rememberOnUnlock")
                        Text("会话保存在本机钥匙串，主密码不会保存。手动锁定会关闭自动解锁。")
                    } else {
                        Text("主密码仅用于本次解锁，不会保存。")
                    }
                }
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("重新检查账号") { store.checkAccount() }.buttonStyle(.link)
                    Spacer()
                    Button("解锁密码库", systemImage: "lock.open", action: store.unlock)
                        .buttonStyle(WorkspacePrimaryButtonStyle()).disabled(store.masterPassword.isEmpty)
                }
            }.disabled(store.activity != nil)
        }
    }
}

extension BitwardenView {
    private var searchBar: some View {
        HStack(spacing: AppTokens.rowGap) {
            LocalToolSearchField(prompt: "搜索名称、用户名或网站", text: $store.query, focusRequest: focusSearch,
                                 findTitle: "查找登录项", onSubmit: store.search, literalInput: true)
            Button("搜索", systemImage: "magnifyingglass", action: store.search)
                .buttonStyle(WorkspacePrimaryButtonStyle()).disabled(!store.canSearch)
            Spacer(minLength: 0)
            if let account = store.account {
                Text(account.email).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }.disabled(store.activity != nil)
    }

    @ViewBuilder private var results: some View {
        if let items = store.results, !items.isEmpty {
            AppSplit(storageKey: "bitwarden.listWidth", ideal: 260, minLeading: 195, minTrailing: 310) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(items.count) 个登录项").font(.callout).foregroundStyle(.secondary).padding(12)
                    List(items, selection: Binding(get: { store.selected?.id }, set: store.select)) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.name).font(.headline).lineLimit(1)
                            Text(verbatim: item.username.isEmpty ? item.host ?? "未填写用户名" : item.username)
                                .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }.frame(minHeight: AppTokens.minRowHeight).tag(item.id)
                    }.listStyle(.inset).scrollContentBackground(.hidden).disabled(store.activity != nil)
                }
            } trailing: {
                if let selected = store.selected { details(selected) }
                else { AppEmptyState("选择登录项", symbol: "key", description: "请核对账号后再查看或复制密码。") }
            }.appSurface()
        } else if store.results != nil {
            AppEmptyState("没有匹配的登录项", symbol: "magnifyingglass", description: "试试其他关键词，或同步后重新查询。",
                          actionTitle: "同步后重查", action: store.sync)
        } else {
            AppEmptyState("查询登录密码", symbol: "key.horizontal", description: "输入关键词并按回车搜索。查询和密码只在本机处理。")
        }
    }

    private func details(_ item: BitwardenLogin) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                Text(verbatim: item.name).font(AppTokens.pageTitle).fixedSize(horizontal: false, vertical: true)
                if let host = item.host { Text(verbatim: host).foregroundStyle(.secondary) }
                Divider()
                LabeledContent("用户名") {
                    Text(verbatim: item.username.isEmpty ? "未填写" : item.username)
                    if !item.username.isEmpty {
                        Button("复制用户名", systemImage: "doc.on.doc") { store.copyUsername(for: item) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("复制用户名")
                            .disabled(store.activity != nil)
                    }
                }
                if item.restricted {
                    AppBanner(BitwardenError.restricted.localizedDescription, severity: .warning)
                } else {
                    Text(verbatim: store.revealed ?? "••••••••••••")
                        .font(.title3.monospaced()).textSelection(.disabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusControl))
                        .accessibilityLabel(store.revealed == nil ? "密码已隐藏" : "密码已显示")
                    HStack {
                        Button(store.revealed == nil ? "显示" : "隐藏", systemImage: store.revealed == nil ? "eye" : "eye.slash") {
                            if store.revealed != nil { store.hide() } else { store.access(.reveal) }
                        }.buttonStyle(WorkspaceOutlineButtonStyle())
                        Button("复制密码", systemImage: "doc.on.doc") { store.access(.copy) }
                            .buttonStyle(WorkspacePrimaryButtonStyle())
                    }.disabled(store.activity != nil)
                    Text("验证 Mac 身份后可查看或复制。显示 15 秒，复制 30 秒后清除。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(AppTokens.cardPadding)
        }
    }
}

extension View {
    /// Attach only to the current local UI. The session outlives the presenting view.
    func bitwardenHost(_ store: BitwardenStore, id: UUID) -> some View {
        modifier(BitwardenHost(store: store, id: id))
    }
}

private struct BitwardenHost: ViewModifier {
    let store: BitwardenStore
    let id: UUID
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .privacySensitive()
            .background(BitwardenHostWindow(store: store, id: id).allowsHitTesting(false))
            .onAppear {
                guard store.hostID == nil || store.hostID == id else { return }
                if store.phase == .checking || store.phase == .paused { store.checkAccount() }
            }
            .onChange(of: store.hostID) { _, owner in
                if owner == id && (store.phase == .checking || store.phase == .paused) { store.checkAccount() }
            }
            .onDisappear { store.leaveHost(id) }
            .onChange(of: enabled) { _, enabled in
                if !enabled, store.hostID == id { store.concealForBackground() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                if store.hostID == id { store.resignFocus() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willHideNotification)) { _ in
                if store.hostID == id { store.concealForBackground() }
            }
    }
}

private extension BitwardenStore {
    func leaveHost(_ id: UUID) {
        // SwiftUI may finish removing a previous card after its replacement has appeared.
        guard hostID == id else { return }
        hostID = nil
        window = nil
        clearTransientState()
    }
}

private struct BitwardenHostWindow: NSViewRepresentable {
    let store: BitwardenStore
    let id: UUID

    func makeNSView(context: Context) -> NSView { BitwardenWindowRegistrationView(store: store, id: id) }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class BitwardenWindowRegistrationView: NSView {
    private weak var store: BitwardenStore?
    private let id: UUID

    init(store: BitwardenStore, id: UUID) {
        self.store = store
        self.id = id
        super.init(frame: .zero)
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification, NSWindow.didEndSheetNotification,
                     NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { store?.leaveHost(id); return }
        if let owner = store?.window, owner !== window, owner.isKeyWindow, !window.isKeyWindow { return }
        register(window)
    }

    private func register(_ window: NSWindow) {
        guard let store else { return }
        if let previous = store.hostID, previous != id { store.leaveHost(previous) }
        store.hostID = id
        store.window = window
    }

    @objc private func windowChanged(_ notification: Notification) {
        guard let store, let window, let sender = notification.object as? NSWindow else { return }
        // Restore the inline host when the manual sheet closes above it.
        if notification.name == NSWindow.didBecomeKeyNotification, sender === window, store.window !== window {
            register(window)
        }
        guard store.hostID == id, sender === window || sender === window.sheetParent else { return }
        switch notification.name {
        case NSWindow.didResignKeyNotification where sender === window: store.resignFocus()
        case NSWindow.willMiniaturizeNotification: store.concealForBackground()
        case NSWindow.willCloseNotification: store.leaveHost(id)
        // didEndSheet comes from the parent. Ignore this window's own child alerts.
        case NSWindow.didEndSheetNotification where sender !== window: store.leaveHost(id)
        default: break
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}
