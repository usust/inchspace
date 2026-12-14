import Translation
import XCTest
@testable import inchspace

@MainActor
final class AIChatSystemToolsTests: XCTestCase {
    private final class Cache: AIChatXenCache {
        var clusters: [XenCluster] = []
        var error: String?
        var states: [UUID: XenConnectionState] = [:]
        var reads = 0

        func state(_ id: UUID) -> XenConnectionState {
            reads += 1
            return states[id] ?? XenConnectionState()
        }

        func add(_ state: XenConnectionState) {
            let cluster = XenCluster(name: "private-cluster", address: "https://private.invalid", username: "private-user")
            clusters.append(cluster)
            states[cluster.id] = state
        }
    }

    private let cache = Cache()

    private func tools(network: @escaping @MainActor () async -> HotspotNetwork? = { XCTFail(); return nil },
                       translation: @escaping @MainActor () async -> LanguageAvailability.Status = { XCTFail(); return .unsupported },
                       openImage: @escaping @MainActor () -> Bool = { XCTFail(); return false }) -> AIChatSystemTools {
        AIChatSystemTools(cache: cache, network: network, translation: translation, openImage: openImage)
    }

    private func expect(_ expectedError: AIChatToolError, from tool: AIChatTool, using tools: AIChatSystemTools,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await tools.execute(tool)
            XCTFail("不应返回结果", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? AIChatToolError, expectedError, file: file, line: line)
        }
    }

    func testHotspotOnlyReportsLocalConditionsAndFixedAdvice() async throws {
        let wifi = HotspotInterface(device: "private-wifi-device", name: "private-wifi-name", kind: .wifi)
        let wired = HotspotInterface(device: "private-wired-device", name: "private-wired-name", kind: .upstream)
        let cases: [(HotspotNetwork, String)] = [
            (.init(hasNetworkPath: false, primaryDevices: [], interfaces: [wifi]), "网络路径不可用"),
            (.init(hasNetworkPath: true, primaryDevices: [wired.device], interfaces: [wired]), "未找到可供共享的 Wi-Fi 接口"),
            (.init(hasNetworkPath: true, primaryDevices: [wifi.device], interfaces: [wifi]), "唯一的 Wi-Fi 接口正用于上网"),
            (.init(hasNetworkPath: true, primaryDevices: ["private-vpn"], interfaces: [wifi]), "核实上网来源"),
            (.init(hasNetworkPath: true, primaryDevices: [wired.device], interfaces: [wired, wifi]), "有 1 个独立 Wi-Fi 接口可供配置")
        ]
        for (snapshot, expected) in cases {
            let result = try await tools(network: { snapshot }).execute(.hotspotStatus)
            XCTAssertTrue(result.summary.contains(expected))
            XCTAssertTrue(result.summary.contains("本次未检查互联网共享开关"))
            XCTAssertFalse(result.summary.contains("private"))
            XCTAssertFalse(result.submitted)
            XCTAssertNil(result.file)
        }
        await expect(.unavailable, from: .hotspotStatus, using: tools(network: { nil }))
    }

    func testTranslationAvailabilityNeverStartsTranslationOrImageSelection() async throws {
        let cases: [(LanguageAvailability.Status, String)] = [
            (.installed, "已安装"), (.supported, "尚未安装。本次检查未下载语言包"), (.unsupported, "暂不支持")
        ]
        for (status, expected) in cases {
            let result = try await tools(translation: { status }).execute(.translationStatus)
            XCTAssertTrue(result.summary.contains("英译简体中文"))
            XCTAssertTrue(result.summary.contains(expected))
            XCTAssertFalse(result.submitted)
            XCTAssertNil(result.file)
        }
    }

    func testImageTranslationOnlySubmitsOnePickerRequestAndHonorsBusyState() async throws {
        var opened = 0
        let system = tools(openImage: { opened += 1; return true })
        let result = try await system.execute(.translateImage)
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(result.submitted)
        XCTAssertNil(result.file)
        XCTAssertEqual(result.summary, "已请求打开本机图片选择器。请手动选择图片，在翻译窗口查看结果。图片和译文不会发送给 AI。")
        await expect(.unavailable, from: .translateImage, using: tools(openImage: { false }))
        XCTAssertEqual(cache.reads, 0)
    }

    func testXenAggregatesOnlyConfiguredClustersAndRealVMsUsingFixedStates() async throws {
        var records = ["Running", "Halted", "Suspended", "Paused", "private-state"].map { state in
            XenRecord(id: "private-id", kind: .vm, fields: ["power_state": .string(state), "status": .string("private-status"),
                                                             "name_label": .string("private-vm")])
        }
        for flag in ["is_a_template", "is_a_snapshot", "is_control_domain"] {
            records.append(.init(id: "private-id", kind: .vm, fields: [flag: .bool(true)]))
        }
        cache.add(.init(connected: true, poolUUID: "private-pool", records: [.vm: records]))
        cache.add(.init(connecting: true))
        cache.add(.init(records: [.vm: []], errors: [.vm: "private-error"], connectionError: "private-connection"))
        cache.states[UUID()] = .init(connected: true, records: [.vm: records])
        let result = try await tools().execute(.xenSummary)
        XCTAssertEqual(cache.reads, 3)
        XCTAssertEqual(result.summary, "本机已配置 3 个 Xen 集群，已连接 1 个，连接中 1 个，未连接 1 个。"
            + "有 1 个集群存在连接或虚拟机列表读取异常。仅统计已有列表缓存的 2 个集群。"
            + "虚拟机共 5 台，运行中 1 台，已关机 1 台，已暂停 1 台，已挂起 1 台，状态未知 1 台。本次未联网查询，缓存可能已过时。")
        XCTAssertFalse(result.submitted)
        XCTAssertNil(result.file)
    }

    func testXenDistinguishesUnavailableMissingAndEmptyCacheAndLimitsLargeSnapshots() async throws {
        let system = tools()
        cache.error = "private-error"
        await expect(.unavailable, from: .xenSummary, using: system)
        cache.error = nil
        let empty = try await system.execute(.xenSummary)
        XCTAssertEqual(empty.summary, "本机未配置 Xen 集群。")
        cache.add(.init())
        let missing = try await system.execute(.xenSummary)
        XCTAssertTrue(missing.summary.contains("尚无虚拟机列表缓存"))
        XCTAssertFalse(missing.summary.contains("虚拟机共 0 台"))
        cache.add(.init(records: [.vm: []]))
        let zero = try await system.execute(.xenSummary)
        XCTAssertTrue(zero.summary.contains("虚拟机共 0 台"))
        let vm = XenRecord(id: "private-id", kind: .vm, fields: [:])
        cache.add(.init(records: [.vm: Array(repeating: vm, count: 100_001)]))
        await expect(.oversized, from: .xenSummary, using: system)
    }

    func testCancellationSuppressesImagePickerAndDiscardsLateResults() async throws {
        let system = tools(network: { withUnsafeCurrentTask { $0?.cancel() }; return nil })
        let before = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await system.execute(.translateImage)
        }
        let during = Task { try await system.execute(.hotspotStatus) }
        for task in [before, during] {
            do { _ = try await task.value; XCTFail("不应返回已取消的请求") }
            catch is CancellationError {}
        }
        await expect(.invalidCall, from: .openTerminal, using: system)
    }
}
