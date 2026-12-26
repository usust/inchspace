import AppKit
import Network
import SwiftUI

enum HotspotCopyOutcome: Equatable {
    case copied
    case failed

    init(didWrite: Bool) {
        self = didWrite ? .copied : .failed
    }

    var announcement: String {
        switch self {
        case .copied: "已复制"
        case .failed: "复制失败，请重试"
        }
    }

    var errorMessage: String? {
        switch self {
        case .copied: nil
        case .failed: "无法复制到剪贴板，请手动选择并复制。"
        }
    }
}

enum HotspotClipboardWriter {
    static func copy(_ value: String, to pasteboard: NSPasteboard = .general) -> HotspotCopyOutcome {
        pasteboard.clearContents()
        return HotspotCopyOutcome(didWrite: pasteboard.setString(value, forType: .string))
    }
}

struct HotspotAssistantView: WorkspacePage {
    @State private var network: HotspotNetwork?
    @State private var readFailed = false
    @State private var refreshID = 0
    @State private var settingsFailed = false
    @State private var copyFailure: String?

    @State private var refreshing = true
    private let settingsPath = "系统设置 → 通用 → 共享 → 互联网共享"

    var pageContent: some View {
        AppPage(.form) {
            if let copyFailure {
                AppBanner(copyFailure, severity: .error, actionTitle: "关闭") { self.copyFailure = nil }
            }
            if settingsFailed {
                AppBanner("无法打开系统设置。请前往\(settingsPath)。", severity: .error, retry: openSharingSettings)
            }
            if let network {
                AppCard {
                    VStack(alignment: .leading, spacing: 12) {
                        AppStatusBadge(network.hasNetworkPath ? "本机已联网" : "本机未联网", severity: network.hasNetworkPath ? .success : .neutral)
                        let sources = network.sources.isEmpty ? "待确认" : network.sources.map(\.label).joined(separator: "、")
                        let outlets = network.routeDiagram().guestPorts
                        let targets = outlets.isEmpty ? "待确认" : outlets.map(\.label).joined(separator: "、")
                        LabeledContent("上网来源 → 可用共享端口", value: "\(sources) → \(targets)")
                        Text("共享是否开启，请在系统设置中确认。").font(.callout).foregroundStyle(.secondary)
                        Divider()
                        advice(network.advice).font(.callout)
                        HStack {
                            if !network.sources.isEmpty {
                                Button("复制接口名") { copy(network.sources.map(\.device).joined(separator: "\n")) }
                            }
                            Button("复制设置路径") { copy(settingsPath) }
                        }.buttonStyle(.bordered)
                    }
                }
                DisclosureGroup("查看连接示意") { HotspotRouteView(network: network) }
            } else if readFailed {
                AppBanner("未能读取网络接口。请重新检测，或在系统设置中查看共享选项。", severity: .error, retry: refresh)
            }
            DisclosureGroup("如何开启访客热点") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("在「\(settingsPath)」中打开详细设置。")
                    Text("选择上网接口作为来源，选择供访客使用的 Wi-Fi 接口作为共享端口。")
                    Text("在「Wi-Fi 选项」设置热点名称、安全性和密码，然后打开互联网共享。")
                    Text("让访客加入该 Wi-Fi 并打开网页，确认可以联网。")
                }.font(.callout).foregroundStyle(.secondary).padding(.top, 8)
            }
        }
        .appWindowToolbar(.hotspot, subtitle: "检查上网接口与访客共享方式") {
            if refreshing { ProgressView("正在检测接口").controlSize(.small) }
            Button("重新检测", systemImage: "arrow.clockwise", action: refresh)
                .disabled(refreshing).help(refreshing ? "正在读取网络接口" : "检查共享接口")
                .accessibilityLabel("重新检测网络接口")
            Button("打开共享设置…", systemImage: "gearshape", action: openSharingSettings)
                .appPrimaryToolbarAction()
                .accessibilityLabel("打开互联网共享设置").help("打开系统设置中的互联网共享")
        }
        .appCommands {
            if !refreshing { AppCommand("重新检测接口", key: "r", modifiers: .command, action: refresh) }
            AppCommand("打开互联网共享设置…", action: openSharingSettings)
        }
        .task(id: refreshID) {
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await path in monitor {
                let snapshot = await HotspotNetwork.read(hasNetworkPath: path.status == .satisfied)
                guard !Task.isCancelled else { return }
                network = snapshot
                readFailed = snapshot == nil
                refreshing = false
            }
        }
    }

    private func refresh() { refreshing = true; refreshID += 1 }

    private func copy(_ value: String) {
        let outcome = HotspotClipboardWriter.copy(value)
        copyFailure = outcome.errorMessage
        AccessibilityNotification.Announcement(outcome.announcement).post()
    }

    @ViewBuilder private func advice(_ advice: HotspotNetwork.Advice) -> some View {
        switch advice {
        case .offline:
            Text("请先让 Mac 连上可用网络。用网线或 iPhone USB 上网后，可将 Wi-Fi 留给客人。")
        case .noWiFi:
            Text("未检测到可用的 Wi-Fi 接口。请检查 Mac 的无线网卡或连接兼容的无线网卡，然后重新检测。")
        case .singleWiFi:
            Text("这块 Wi-Fi 正用于上网。可选用已联网的以太网或 iPhone USB 作为共享来源，把 Wi-Fi 留给客人。若使用第二块无线网卡，请在系统设置中确认能分别选中两块网卡。")
        case .checkSource:
            Text("当前无法确定唯一的物理上网接口。使用 VPN 或多个网络时，请到系统设置确认上网来源和独立的 Wi-Fi 共享端口。")
        case let .configure(source, outlets):
            Text("建议从「\(source.name)」共享，在系统提供的端口中选择 \(outlets.map(\.label).joined(separator: " 或 ")) 供客人连接。")
        }
    }

    private func openSharingSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension?Internet")!
        settingsFailed = !NSWorkspace.shared.open(url)
    }
}
