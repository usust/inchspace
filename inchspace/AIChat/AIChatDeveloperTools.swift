import Darwin
import Foundation
import Network

/// Each loader runs only after approval for its own tool. Only aggregate counts and sleep times leave this type.
@MainActor
struct AIChatDeveloperTools {
    private let environmentWorker: @Sendable () -> EnvironmentVariableService
    private let loadHosts: @Sendable () throws -> HostsDocument
    private let loadPath: @Sendable () throws -> String?
    private let loadSleepOutput: @Sendable () throws -> String
    private let loadPorts: @Sendable () throws -> [OccupiedPort]

    init(environment: EnvironmentVariableService,
         loadHosts: @escaping @Sendable () throws -> HostsDocument = { try HostsService().load() },
         loadPath: @escaping @Sendable () throws -> String? = { AppEnvironmentStore.shared.environment()["PATH"] },
         loadSleepOutput: @escaping @Sendable () throws -> String = { try SleepConfiguration.loadOutput() },
         loadPorts: @escaping @Sendable () throws -> [OccupiedPort] = { try PortService.load() }) {
        self.environmentWorker = environment.worker()
        self.loadHosts = loadHosts
        self.loadPath = loadPath
        self.loadSleepOutput = loadSleepOutput
        self.loadPorts = loadPorts
    }

    @concurrent func execute(_ tool: AIChatTool) async throws -> AIChatToolOutput {
        do {
            try Task.checkCancellation()
            let summary: String
            switch tool {
            case .hostsSummary: summary = try Self.hostsSummary(loadHosts())
            case .environmentSummary: summary = try Self.environmentSummary(environmentWorker())
            case .pathSummary: summary = try Self.pathSummary(loadPath())
            case .sleepSettings: summary = try Self.sleepSummary(loadSleepOutput())
            case .portSummary: summary = try Self.portSummary(loadPorts())
            default: throw AIChatToolError.invalidCall
            }
            try Task.checkCancellation()
            return .init(summary)
        } catch is CancellationError { throw CancellationError() }
        catch let error as AIChatToolError { throw error }
        catch { throw AIChatToolError.executionFailed }
    }

    nonisolated private static func hostsSummary(_ document: HostsDocument) throws -> String {
        var enabled = 0, disabled = 0, duplicates = 0, multiple = 0, count = 0
        var byHost = [String: Set<Data>]()
        for line in document.lines {
            try Task.checkCancellation()
            guard let entry = line.entry else { continue }
            guard entry.enabled else { disabled += 1; continue }
            enabled += 1
            guard let address = IPv4Address(entry.address)?.rawValue ?? IPv6Address(entry.address)?.rawValue else { continue }
            for hostname in entry.hostnames {
                count += 1
                guard count <= 100_000 else { throw AIChatToolError.oversized }
                // Hosts with both an IPv4 and an IPv6 address are normal. Group by address family.
                let key = "\(address.count):\(hostname.lowercased())"
                if !byHost[key, default: []].insert(address).inserted { duplicates += 1 }
                else if byHost[key]?.count == 2 { multiple += 1 }
            }
        }
        return "Hosts 映射启用 \(enabled) 行，停用 \(disabled) 行。启用项中主机名与 IP 均相同的重复映射 \(duplicates) 项，同一主机名对应多个不同 IPv4 或多个不同 IPv6 地址的有 \(multiple) 组。"
    }

    nonisolated private static func environmentSummary(_ service: EnvironmentVariableService) throws -> String {
        // listEnvironmentVariables() also updates the global environment and checks directories.
        // Reuse the same supported files and parser without either side effect or expanding values.
        var active = Set<String>(), repeated = Set<String>(), disabled = 0, issues = 0, scanned = 0
        for url in service.shellConfigURLs {
            try Task.checkCancellation()
            let text: String
            do {
                guard let file = try readConfiguration(url) else { continue }
                text = file
            } catch { issues += 1; continue }
            scanned += 1
            let declarations = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#"), !trimmed.hasPrefix(ShellEnvironmentParser.disabledPrefix) { return nil }
                guard let index = trimmed.firstIndex(of: "=") else { return trimmed }
                return String(trimmed[...index])
            }
            let parsed = ShellEnvironmentParser.parse(declarations.joined(separator: "\n"), inheritedEnvironment: [:])
            var lines = Set<Int>()
            for item in parsed.definitions where lines.insert(item.assignmentLineIndex).inserted {
                try Task.checkCancellation()
                guard item.isEnabled else { disabled += 1; continue }
                if !active.insert(item.name).inserted { repeated.insert(item.name) }
            }
        }
        if scanned == 0 && issues > 0 { throw AIChatToolError.unavailable }
        return "已读取 \(scanned) 个 Shell 配置文件，读取异常 \(issues) 个。已启用 \(active.count) 个变量，其中 \(repeated.count) 个重复定义，另有 \(disabled) 条停用声明。"
    }

    /// Only regular files in the service's fixed list. Ignore absent files and report other failures as a count.
    nonisolated private static func readConfiguration(_ url: URL) throws -> String? {
        let path = url.path
        let local = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = open(local, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        if fd == -1 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw AIChatToolError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let limit = 512 * 1024
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= limit else {
            throw AIChatToolError.unavailable
        }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == info.st_size, !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
            throw AIChatToolError.unavailable
        }
        return text
    }

    nonisolated private static func pathSummary(_ value: String?) throws -> String {
        guard let value else { return "当前应用未设置 PATH。" }
        guard value.utf8.count <= 256 * 1024 else { throw AIChatToolError.oversized }
        let entries = value.split(separator: ":", maxSplits: 8192, omittingEmptySubsequences: false)
        guard entries.count <= 8192 else { throw AIChatToolError.oversized }
        var seen = Set<Substring>(), duplicates = 0, empty = 0
        for var directory in entries {
            try Task.checkCancellation()
            if directory.isEmpty { empty += 1; continue }
            while directory.last == "/" && directory.utf8.count > 1 { directory.removeLast() }
            if !seen.insert(directory).inserted { duplicates += 1 }
        }
        return "当前应用 PATH 共 \(entries.count) 项，非空目录去重后 \(seen.count) 项，重复 \(duplicates) 项，空项 \(empty) 个。"
    }

    nonisolated private static func sleepSummary(_ output: String) throws -> String {
        guard output.utf8.count <= 64 * 1024 else { throw AIChatToolError.oversized }
        let times = SleepConfiguration.readings(output)
        let summaries = [("电池供电", times.battery), ("接通电源", times.power)].compactMap { title, settings -> String? in
            let values = [("系统睡眠", settings.sleep), ("屏幕休眠", settings.display)].compactMap { label, minutes -> String? in
                guard let minutes, minutes >= 0 else { return nil }
                return minutes == 0 ? "\(label)设为永不" : "\(label)设为 \(minutes) 分钟"
            }
            guard !values.isEmpty else { return nil }
            return title + "时，" + values.joined(separator: "，") + "。"
        }
        guard !summaries.isEmpty else { throw AIChatToolError.unavailable }
        return summaries.joined()
    }

    nonisolated private static func portSummary(_ entries: [OccupiedPort]) throws -> String {
        guard entries.count <= 100_000 else { throw AIChatToolError.oversized }
        var tcp = Set<Int>(), udp = Set<Int>()
        for entry in entries {
            try Task.checkCancellation()
            guard let port = Int(entry.port), (1...65535).contains(port) else { continue }
            if entry.transport == "TCP" { tcp.insert(port) }
            if entry.transport == "UDP" { udp.insert(port) }
        }
        return "本机端口号去重后共占用 \(tcp.union(udp).count) 个，TCP 监听 \(tcp.count) 个，UDP 占用 \(udp.count) 个。"
    }
}
