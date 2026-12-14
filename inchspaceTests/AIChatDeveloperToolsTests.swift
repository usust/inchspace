import XCTest
@testable import inchspace

@MainActor
final class AIChatDeveloperToolsTests: XCTestCase {
    private let folder = URL.temporaryDirectory.appending(path: "AIChatDeveloper.\(UUID())")

    private func tools(hosts: @escaping @Sendable () throws -> HostsDocument = { XCTFail(); throw AIChatToolError.unavailable },
                       path: @escaping @Sendable () throws -> String? = { XCTFail(); return nil },
                       sleep: @escaping @Sendable () throws -> String = { XCTFail(); return "" },
                       ports: @escaping @Sendable () throws -> [OccupiedPort] = { XCTFail(); return [] }) -> AIChatDeveloperTools {
        let service = EnvironmentVariableService(homeDirectory: folder, processEnvironment: ["PROCESS_ONLY": "private-value"],
                                                 updatesEnvironmentStore: false)
        return AIChatDeveloperTools(environment: service, loadHosts: hosts, loadPath: path, loadSleepOutput: sleep, loadPorts: ports)
    }

    private func createHome() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { [folder] in try FileManager.default.removeItem(at: folder) }
    }

    private func expect(_ error: AIChatToolError, from query: AIChatTool, using tools: AIChatDeveloperTools,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await tools.execute(query)
            XCTFail("不应返回结果", file: file, line: line)
        } catch let actual as AIChatToolError {
            XCTAssertEqual(actual, error, file: file, line: line)
        } catch {
            XCTFail("不应返回原始服务错误", file: file, line: line)
        }
    }

    func testHostsDeduplicatesAliasesByFamilyAndIgnoresDisabledMappings() async throws {
        let reader = tools(hosts: {
            XCTAssertFalse(Thread.isMainThread)
            return HostsParser().parse("""
                # private comment
                127.0.0.1 localhost private.local
                ::1 localhost
                127.0.0.1 PRIVATE.LOCAL # hidden
                127.0.0.2 private.local
                127.0.0.3 private.local
                # inchspace:disabled 127.0.0.3 private.local
                """)
        })
        let answer = try await reader.execute(.hostsSummary)
        XCTAssertEqual(answer.summary, "Hosts 映射启用 5 行，停用 1 行。启用项中主机名与 IP 均相同的重复映射 1 项，同一主机名对应多个不同 IPv4 或多个不同 IPv6 地址的有 1 组。")
        XCTAssertFalse(answer.submitted)
        XCTAssertNil(answer.file)
    }

    func testEnvironmentScansOnlyStaticFileDeclarationsWithoutExpandingOrExecutingValues() async throws {
        try createHome()
        let profile = folder.appending(path: ".profile")
        let marker = folder.appending(path: "not-created")
        let payload = Data("""
            export PRIVATE_VAR='private-value'
            # [inchspace disabled] export DISABLED_VAR=private
            VALUE=$(touch \(marker.path))
            export VALUE
            export VALUE
            """.utf8)
        try payload.write(to: profile)
        try Data("export PRIVATE_VAR=$PRIVATE_VAR$PRIVATE_VAR\n".utf8).write(to: folder.appending(path: ".zprofile"))
        try Data([0xff]).write(to: folder.appending(path: ".zshrc"))
        try Data("export UNSUPPORTED_FILE=private".utf8).write(to: folder.appending(path: ".env"))
        let answer = try await tools().execute(.environmentSummary)
        XCTAssertEqual(answer.summary, "已读取 2 个 Shell 配置文件，读取异常 1 个。已启用 2 个变量，其中 1 个重复定义，另有 1 条停用声明。")
        XCTAssertEqual(try Data(contentsOf: profile), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testEnvironmentEmptyUnreadableAndPartialScansAreDistinct() async throws {
        try createHome()
        let reader = tools()
        let empty = try await reader.execute(.environmentSummary)
        XCTAssertEqual(empty.summary, "已读取 0 个 Shell 配置文件，读取异常 0 个。已启用 0 个变量，其中 0 个重复定义，另有 0 条停用声明。")
        let hidden = folder.appending(path: "private-file")
        try Data("export HIDDEN=1".utf8).write(to: hidden)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: ".profile"), withDestinationURL: hidden)
        try Data(repeating: 65, count: 512 * 1024 + 1).write(to: folder.appending(path: ".bashrc"))
        await expect(.unavailable, from: .environmentSummary, using: reader)
        try Data("export SAFE=1".utf8).write(to: folder.appending(path: ".zshrc"))
        let partial = try await reader.execute(.environmentSummary)
        XCTAssertEqual(partial.summary, "已读取 1 个 Shell 配置文件，读取异常 2 个。已启用 1 个变量，其中 0 个重复定义，另有 0 条停用声明。")
    }

    func testPathPreservesEmptyFieldsAndCountsRedundantDirectoriesWithoutDisclosingPaths() async throws {
        let answer = try await tools(path: { ":/private-bin::/private-bin/:/other:" }).execute(.pathSummary)
        XCTAssertEqual(answer.summary, "当前应用 PATH 共 6 项，非空目录去重后 2 项，重复 1 项，空项 3 个。")
        let missing = try await tools(path: { nil }).execute(.pathSummary)
        XCTAssertEqual(missing.summary, "当前应用未设置 PATH。")
        await expect(.oversized, from: .pathSummary, using: tools(path: { String(repeating: ":", count: 8192) }))
    }

    func testSleepSettingsExcludeAnnotationsAndMissingHardware() async throws {
        let output = "AC Power:\n sleep 0 (private-reason)\n displaysleep 12"
        let desktop = try await tools(sleep: { output }).execute(.sleepSettings)
        XCTAssertEqual(desktop.summary, "接通电源时，系统睡眠设为永不，屏幕休眠设为 12 分钟。")
        XCTAssertNil(SleepConfiguration.readings(output).battery.sleep)
        XCTAssertEqual(SleepConfiguration.parse(output).batterySleep, SleepConfiguration().batterySleep)
        let laptop = try await tools(sleep: {
            "Battery Power:\n sleep 20\n displaysleep 5\n AC Power:\n displaysleep 0\n UPS Power:\n sleep 90"
        }).execute(.sleepSettings)
        XCTAssertEqual(laptop.summary, "电池供电时，系统睡眠设为 20 分钟，屏幕休眠设为 5 分钟。接通电源时，屏幕休眠设为永不。")
        await expect(.unavailable, from: .sleepSettings, using: tools(sleep: { "AC Power:\n sleep unknown" }))
    }

    func testPortsCountUniqueNumbersWithoutDisclosingProcessesOrAddresses() async throws {
        let answer = try await tools(ports: {
            XCTAssertFalse(Thread.isMainThread)
            return [OccupiedPort(pid: 123, process: "private-one", transport: "TCP", address: "127.0.0.1:5353"),
                    OccupiedPort(pid: 456, process: "private-two", transport: "TCP", address: "[::1]:5353"),
                    OccupiedPort(pid: 789, process: "private-three", transport: "UDP", address: "*:5353"),
                    OccupiedPort(pid: 789, process: "private-three", transport: "UDP", address: "*:5700")]
        }).execute(.portSummary)
        XCTAssertEqual(answer.summary, "本机端口号去重后共占用 2 个，TCP 监听 1 个，UDP 占用 2 个。")
    }

    func testCancellationAndFailuresNeverExposeLocalErrorsOrDispatchUnrelatedTools() async throws {
        let reader = tools(hosts: { throw SystemToolError(message: "private-host") },
                           sleep: { throw SystemToolError(message: "private-sleep") },
                           ports: { withUnsafeCurrentTask { $0?.cancel() }; return [] })
        await expect(.executionFailed, from: .hostsSummary, using: reader)
        await expect(.executionFailed, from: .sleepSettings, using: reader)
        await expect(.invalidCall, from: .openTerminal, using: reader)
        let cancelled = Task { try await reader.execute(.portSummary) }
        do { _ = try await cancelled.value; XCTFail("已取消的读取不应返回结果") }
        catch is CancellationError {}
    }
}
