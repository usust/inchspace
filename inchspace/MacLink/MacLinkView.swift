import AppKit
import SwiftUI

struct MacLinkView: WorkspacePage {
    @ObservedObject var manager: ServerManager
    @ObservedObject private var cloud: MacCloudModel
    let openSFTP: (Server, String?) -> Void
    let openSystem: (MacLinkRequest) async throws -> Void
    @StateObject private var store: MacLinkStore
    @Environment(\.isEnabled) private var enabled
    @State private var pathObserver = NetworkHealthPathObserver()
    @State private var localHost = MacLinkLocal.host
    @State private var path: NetworkHealthPath?
    @State private var sheet: Sheet?
    @State private var removing: MacLinkDevice?
    @State private var screen: MacLinkDevice?
    @State private var feedback: Feedback?
    @State private var opening = false
    @State private var showManualGuide = false

    init(manager: ServerManager, openSFTP: @escaping (Server, String?) -> Void,
         store: MacLinkStore? = nil, openSystem: @escaping (MacLinkRequest) async throws -> Void = { try await $0.open() },
         cloud: MacCloudModel? = nil) {
        self.manager = manager
        self.openSFTP = openSFTP
        _store = StateObject(wrappedValue: store ?? MacLinkStore())
        self.openSystem = openSystem
        self.cloud = cloud ?? .shared
    }

    private enum Sheet: Identifiable {
        enum Source { case manual, nearby, internet }
        case add(Source), edit(MacLinkDevice), login(ServerEditorPresentation)
        case grant(MacCloudPeer, URL), files(MacCloudPeer, MacCloudShare), settings, network
        var id: String {
            switch self {
            case .add: "new"
            case .edit(let device): device.id.uuidString
            case .login(let model): model.id.uuidString
            case .grant(let peer, _): "share-" + peer.id
            case .files(let peer, let share): peer.id + share.id.uuidString
            case .settings: "permissions"
            case .network: "network"
            }
        }
    }

    private struct Feedback: Identifiable {
        let id = UUID()
        let text: String
        var severity: AppSeverity = .success
    }

    private var presenting: Bool { sheet != nil || screen != nil || removing != nil }
    private var localAddresses: [String] { MacLinkLocal.addresses(host: localHost, path: path) }

    var pageContent: some View {
        AppPage(.form) {
            if let feedback {
                AppBanner(feedback.text, severity: feedback.severity).id(feedback.id)
            }
            MacCloudPanel(model: cloud, browse: { sheet = .files($0, $1) },
                          share: { sheet = .grant($0, $1) }, manage: { sheet = .settings }, network: { sheet = .network }) { peer in
                guard let host = peer.localHost, !localAddresses.contains(host) else {
                    feedback = Feedback(text: "本机和对方的局域网地址重复，请检查共享设置。", severity: .warning)
                    return
                }
                screen = MacLinkDevice(name: peer.name, host: host)
            }
            if !store.devices.isEmpty || store.loadFailed {
                AppSection("手动添加的设备") {
                    if store.loadFailed {
                        AppBanner("无法读取已保存的设备。请先检查 \(store.file.path)。", severity: .error, retry: store.reload)
                    } else {
                        ForEach(store.devices) { device in deviceCard(device) }
                    }
                }
            }
            DisclosureGroup("其他连接方式与系统共享", isExpanded: $showManualGuide) {
                VStack(alignment: .leading, spacing: AppTokens.sectionGap) {
                    HStack {
                        Button("查找附近设备…", systemImage: "bonjour") { sheet = .add(.nearby) }
                        Button("公网 SSH…", systemImage: "globe") { sheet = .add(.internet) }
                    }.disabled(store.loadFailed)
                    MacSharingGuide(addresses: localAddresses, openSettings: { launch(.settings) }, copy: copy)
                }.padding(.top, AppTokens.rowGap)
            }.font(.body)
        }
        .appWindowToolbar(.macLink, subtitle: "自动发现我的设备，互传文件和远程协助") {
            if opening { ProgressView().controlSize(.small) }
            Button("手动添加…", systemImage: "plus") { sheet = .add(.manual) }
                .labelStyle(.titleAndIcon).help("按内网地址或公网 SSH 入口添加 Mac（⌘N）").disabled(store.loadFailed || opening)
        }
        .appCommands {
            if enabled && !presenting && !opening {
                if cloud.enabled && !cloud.connecting {
                    AppCommand("刷新设备", key: "r") { cloud.refresh() }
                    AppCommand("共享设置…") { sheet = .settings }
                    AppCommand("公网连接…") { sheet = .network }
                }
                if !store.loadFailed {
                    AppCommand("手动添加…", key: "n") { sheet = .add(.manual) }
                    AppCommand("查找附近设备…") { sheet = .add(.nearby) }
                    AppCommand("公网 SSH…") { sheet = .add(.internet) }
                }
                AppCommand("打开共享设置…") { launch(.settings) }
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: presenting)
        .onAppear {
            pathObserver.start { snapshot in
                localHost = MacLinkLocal.host
                path = snapshot
            }
            cloud.setPageVisible(true)
        }
        .onDisappear {
            pathObserver.stop()
            cloud.setPageVisible(false)
        }
        .sheet(item: $sheet) { form in
            switch form {
            case .grant(let peer, let url):
                MacCloudPermissionSheet(model: cloud, peer: peer, url: url)
            case .files(let peer, let folder):
                MacCloudBrowser(peerName: peer.name, share: folder) { try await cloud.send($0, to: peer) }
            case .settings: MacCloudSettingsSheet(model: cloud)
            case .network: MacRelaySettingsView(model: cloud, manager: manager)
            case .add(let source):
                MacLinkEditor(store: store, draft: MacLinkDevice(), editing: false, findNearby: source == .nearby,
                              localHost: localHost, localAddresses: localAddresses, internet: source == .internet)
            case .edit(let device):
                MacLinkEditor(store: store, draft: device, editing: true, findNearby: false,
                              localHost: localHost, localAddresses: localAddresses)
            case .login(let presentation):
                ServerEditorView(manager: manager, presentation: presentation) { _ in
                    feedback = Feedback(text: "登录已就绪。点「远程文件」并核对主机指纹。")
                }
            }
        }
        .alert("打开系统屏幕共享？", isPresented: present($screen), presenting: screen) { device in
            Button("取消", role: .cancel) {}
            Button("打开屏幕共享") { launch(.screen(device)) }
        } message: { device in
            Text("目标为 \(device.title)（\(device.host)）。仅适用于可互通的内网。请确认对方在系统设置中单独开启了屏幕共享。系统会处理登录和控制权限。")
        }
        .alert("移除这台 Mac？", isPresented: present($removing), presenting: removing) { device in
            Button("取消", role: .cancel) {}
            Button("移除设备", role: .destructive) {
                do { try store.remove(device) } catch { feedback = Feedback(text: error.localizedDescription, severity: .error) }
            }
        } message: { device in
            Text("仅移除「\(device.title)」的快捷记录。已连接的会话和文件会保留，登录配置可在「服务器」中单独删除。")
        }
    }

    private func present(_ binding: Binding<MacLinkDevice?>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue != nil }, set: { if !$0 { binding.wrappedValue = nil } })
    }

    private func deviceCard(_ device: MacLinkDevice) -> some View {
        MacLinkCard(device: device, logins: device.logins(in: manager),
                    isLocal: localAddresses.contains(device.host), opening: opening) { action in
            guard store.devices.contains(device) else { return }
            switch action {
            case .edit: sheet = .edit(device)
            case .remove: removing = device
            case .copyAddress: if !device.requiresMigration { copy(device.host) }
            case .addLogin:
                guard !device.requiresMigration else { return }
                sheet = .login(ServerEditorPresentation(macName: device.title, host: device.host, publicSSHPort: device.publicSSHPort))
            case .files: launch(.files(device))
            case .screen: screen = device
            case .remote(let login, let directory):
                guard let current = login.savedConnection(in: device.logins(in: manager)) else {
                    feedback = Feedback(text: "登录配置已变更，请重新选择。", severity: .error)
                    return
                }
                openSFTP(current, directory)
            }
        }
    }

    private func launch(_ request: MacLinkRequest) {
        guard !opening, request.url != nil else { return }
        opening = true
        feedback = nil
        Task {
            defer { opening = false }
            do {
                try await openSystem(request)
                feedback = Feedback(text: request.handoff)
            } catch { feedback = Feedback(text: request.failure, severity: .error) }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) { feedback = Feedback(text: "地址已复制。") }
        else { feedback = Feedback(text: "无法复制地址，请重试。", severity: .error) }
    }
}
