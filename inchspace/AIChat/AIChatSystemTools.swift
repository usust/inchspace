import Foundation
import Network
import Translation

/// The assistant can inspect existing Xen state without access to a client or credentials.
@MainActor
protocol AIChatXenCache: AnyObject {
    var clusters: [XenCluster] { get }
    var error: String? { get }
    func state(_ id: UUID) -> XenConnectionState
}

extension XenStore: AIChatXenCache {}

@MainActor
struct AIChatSystemTools {
    private let cache: any AIChatXenCache
    private let network: @MainActor () async -> HotspotNetwork?
    private let translation: @MainActor () async -> LanguageAvailability.Status
    private let openImage: @MainActor () -> Bool

    init(xen: XenStore) {
        self.init(cache: xen, network: {
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await path in monitor {
                guard !Task.isCancelled else { return nil }
                return await HotspotNetwork.read(hasNetworkPath: path.status == .satisfied)
            }
            return nil
        }, translation: {
            await LanguageAvailability().status(from: Locale.Language(identifier: "en"), to: Locale.Language(identifier: "zh-Hans"))
        }, openImage: {
            let controller = ScreenTranslationController.shared
            guard !controller.isCapturing else { return false }
            controller.openImage()
            return true
        })
    }

    init(cache: any AIChatXenCache, network: @escaping @MainActor () async -> HotspotNetwork?,
         translation: @escaping @MainActor () async -> LanguageAvailability.Status,
         openImage: @escaping @MainActor () -> Bool) {
        self.cache = cache
        self.network = network
        self.translation = translation
        self.openImage = openImage
    }

    func execute(_ tool: AIChatTool) async throws -> AIChatToolOutput {
        try Task.checkCancellation()
        switch tool {
        case .hotspotStatus:
            let snapshot = await network()
            try Task.checkCancellation()
            guard let snapshot else { throw AIChatToolError.unavailable }
            return .init(Self.hotspotSummary(snapshot))
        case .translationStatus:
            let status = await translation()
            try Task.checkCancellation()
            switch status {
            case .installed: return .init("系统英译简体中文语言包已安装。")
            case .supported: return .init("系统支持英译简体中文，语言包尚未安装。本次检查未下载语言包。")
            case .unsupported: return .init("系统暂不支持英译简体中文。")
            @unknown default: throw AIChatToolError.unavailable
            }
        case .translateImage:
            guard openImage() else { throw AIChatToolError.unavailable }
            return .init("已请求打开本机图片选择器。请手动选择图片，在翻译窗口查看结果。图片和译文不会发送给 AI。", submitted: true)
        case .xenSummary:
            return .init(try await xenSummary())
        default: throw AIChatToolError.invalidCall
        }
    }

    private static func hotspotSummary(_ snapshot: HotspotNetwork) -> String {
        let path = snapshot.hasNetworkPath ? "可用" : "不可用"
        let advice: String
        switch snapshot.advice {
        case .offline: advice = "请先连接上游网络。"
        case .noWiFi: advice = "未找到可供共享的 Wi-Fi 接口。"
        case .singleWiFi: advice = "唯一的 Wi-Fi 接口正用于上网，建议改用有线网络上网。"
        case .checkSource: advice = "请在系统设置中核实上网来源和共享接口。"
        case .configure(_, let outlets): advice = "有 \(outlets.count) 个独立 Wi-Fi 接口可供配置，请在系统设置中核实互联网共享。"
        }
        return "本机网络路径\(path)，Wi-Fi 接口 \(snapshot.radios.count) 个，默认上网接口 \(snapshot.primaryDevices.count) 个。"
            + advice + "本次未检查互联网共享开关。"
    }

    private func xenSummary() async throws -> String {
        let clusters = cache.clusters
        guard clusters.count <= 4096 else { throw AIChatToolError.oversized }
        guard !clusters.isEmpty else {
            if cache.error != nil { throw AIChatToolError.unavailable }
            return "本机未配置 Xen 集群。"
        }
        var connected = 0, connecting = 0, failures = 0
        var lists = [[XenRecord]]()
        for cluster in clusters {
            try Task.checkCancellation()
            let state = cache.state(cluster.id)
            if state.connected { connected += 1 }
            else if state.connecting { connecting += 1 }
            if state.connectionError != nil || state.errors[.vm] != nil { failures += 1 }
            if let records = state.records[.vm] { lists.append(records) }
        }
        let prefix = "本机已配置 \(clusters.count) 个 Xen 集群，已连接 \(connected) 个，连接中 \(connecting) 个，未连接 \(clusters.count - connected - connecting) 个。"
            + (failures > 0 ? "有 \(failures) 个集群存在连接或虚拟机列表读取异常。" : "")
        guard !lists.isEmpty else { return prefix + "尚无虚拟机列表缓存，本次未联网查询。" }
        let counts = try await Self.virtualMachines(lists)
        try Task.checkCancellation()
        return prefix + "仅统计已有列表缓存的 \(lists.count) 个集群。" + counts + "本次未联网查询，缓存可能已过时。"
    }

    @concurrent private static func virtualMachines(_ lists: [[XenRecord]]) async throws -> String {
        var inspected = 0, running = 0, halted = 0, paused = 0, suspended = 0, unknown = 0
        for records in lists {
            guard records.count <= 100_000 - inspected else { throw AIChatToolError.oversized }
            inspected += records.count
            for record in records {
                try Task.checkCancellation()
                guard record.isVM else { continue }
                // stateTitle can fall back to server-supplied text. Keep the output vocabulary fixed.
                switch record.state {
                case "Running": running += 1
                case "Halted": halted += 1
                case "Paused": paused += 1
                case "Suspended": suspended += 1
                default: unknown += 1
                }
            }
        }
        return "虚拟机共 \(running + halted + paused + suspended + unknown) 台，运行中 \(running) 台，已关机 \(halted) 台，已暂停 \(paused) 台，已挂起 \(suspended) 台，状态未知 \(unknown) 台。"
    }
}
