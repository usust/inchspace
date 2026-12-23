import Foundation

nonisolated struct ProjectDockerContainer: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let state: String
    let health: String?
    let startedAt: String
    var autoRemove = false

    static func isValidName(_ name: String) -> Bool {
        name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil
    }
}

nonisolated protocol ProjectDockerClient: Sendable {
    func list() async throws -> [ProjectDockerContainer]
    func inspect(_ nameOrID: String) async throws -> ProjectDockerContainer?
    func start(_ id: String) async throws
    func stop(_ id: String) async throws
}

nonisolated struct LocalProjectDockerClient: ProjectDockerClient {
    typealias Locator = @Sendable () throws -> (executable: String, socket: String)
    typealias Executor = @Sendable (String, [String], [String: String], Duration) async throws -> ProcessResult
    private let locate: Locator
    private let execute: Executor

    init(locate: @escaping Locator = { try Self.localEndpoint() },
         execute: @escaping Executor = { executable, arguments, environment, timeout in
             try await OpenSSHProcess.run(executable: executable, arguments: arguments, input: Data(),
                                          environment: environment, timeout: timeout, outputLimit: 512 * 1024)
         }) {
        self.locate = locate
        self.execute = execute
    }

    @concurrent func list() async throws -> [ProjectDockerContainer] {
        let result = try await run(["ls", "--all", "--no-trunc", "--format", "{{.ID}}\t{{.Names}}\t{{.State}}"])
        guard result.status == 0 else { throw Failure.unavailable }
        var ids = Set<String>(), names = Set<String>()
        let containers = try result.output.split(whereSeparator: \.isNewline).map { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3 else { throw Failure.invalidResponse }
            // With --no-trunc Docker also returns legacy links as parent/alias.
            let primary = fields[1].split(separator: ",").filter { !$0.contains("/") }
            guard primary.count == 1 else { throw Failure.invalidResponse }
            let container = try Self.container(id: fields[0], name: primary[0], state: fields[2])
            guard ids.insert(container.id).inserted, names.insert(container.name).inserted else { throw Failure.invalidResponse }
            return container
        }
        return containers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func inspect(_ nameOrID: String) async throws -> ProjectDockerContainer? {
        guard ProjectDockerContainer.isValidName(nameOrID) else { throw Failure.invalidTarget }
        // Health is absent when no health check is configured. Never request the full inspect document.
        let format = "{{.Id}}\t{{.Name}}\t{{.State.Status}}\t{{with index .State \"Health\"}}{{.Status}}{{end}}" +
            "\t{{.State.StartedAt}}\t{{json .HostConfig.AutoRemove}}"
        let result = try await run(["inspect", "--format", format, nameOrID])
        let output = result.output.trimmingCharacters(in: .newlines)
        guard result.status == 0 else {
            if output.hasSuffix("No such container: \(nameOrID)") || output.hasSuffix("No such object: \(nameOrID)") { return nil }
            throw Failure.unavailable
        }
        let fields = output.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 6, fields[1].hasPrefix("/"), !fields[4].isEmpty,
              !fields[4].contains(where: \.isNewline), let autoRemove = Bool(String(fields[5])) else { throw Failure.invalidResponse }
        let health: String?
        switch fields[3] {
        case "", "none": health = nil
        case "starting", "healthy", "unhealthy": health = String(fields[3])
        default: throw Failure.invalidResponse
        }
        var container = try Self.container(id: fields[0], name: fields[1].dropFirst(), state: fields[2],
                                           health: health, startedAt: String(fields[4]))
        container.autoRemove = autoRemove
        // Docker accepts a prefix of a different container's ID as a lookup key.
        guard container.id == nameOrID || container.name == nameOrID else { return nil }
        return container
    }

    func start(_ id: String) async throws {
        guard Self.isFullID(id) else { throw Failure.invalidTarget }
        let result = try await run(["start", id], timeout: .seconds(15))
        guard result.status == 0 else { throw Failure.start }
    }

    func stop(_ id: String) async throws {
        guard Self.isFullID(id) else { throw Failure.invalidTarget }
        let result = try await run(["stop", id], timeout: .seconds(15))
        guard result.status == 0 else { throw Failure.stop }
    }

    private static func isFullID(_ id: String) -> Bool { id.wholeMatch(of: #/[0-9a-f]{64}/#) != nil }

    private static func container(id: Substring, name: Substring, state: Substring,
                                  health: String? = nil, startedAt: String = "") throws -> ProjectDockerContainer {
        guard isFullID(String(id)), ProjectDockerContainer.isValidName(String(name)),
              ["created", "running", "paused", "restarting", "removing", "exited", "dead"].contains(state) else {
            throw Failure.invalidResponse
        }
        return .init(id: String(id), name: String(name), state: String(state), health: health, startedAt: startedAt)
    }

    // Resolve on demand so that a retry works after opening Docker Desktop.
    private static func localEndpoint() throws -> (String, String) {
        let files = FileManager.default
        let paths = ["/Applications/Docker.app/Contents/Resources/bin/docker", NSHomeDirectory() + "/.docker/bin/docker",
                     "/opt/homebrew/bin/docker", "/usr/local/bin/docker"]
        guard let executable = paths.first(where: files.isExecutableFile(atPath:)) else { throw Failure.notInstalled }
        let sockets = [NSHomeDirectory() + "/.docker/run/docker.sock", "/var/run/docker.sock"]
        guard let socket = sockets.first(where: files.fileExists(atPath:)) else { throw Failure.unavailable }
        return (executable, socket)
    }

    @concurrent private func run(_ arguments: [String], timeout: Duration = .seconds(5)) async throws -> ProcessResult {
        try Task.checkCancellation()
        let (executable, socket) = try locate()
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "DOCKER_CONFIG": "/var/empty", "LC_ALL": "C"]
        do {
            return try await execute(executable, ["--host", "unix://" + socket, "container"] + arguments, environment, timeout)
        } catch is CancellationError { throw CancellationError() }
        catch RemoteFileError.timeout { throw Failure.timeout }
        catch { throw Failure.unavailable }
    }

    // Docker diagnostics can contain paths, command lines and credentials. Only surface known messages.
    private enum Failure: LocalizedError {
        case notInstalled, unavailable, timeout, invalidTarget, invalidResponse, start, stop

        var errorDescription: String? {
            switch self {
            case .notInstalled: "未找到 Docker 客户端。请安装 Docker Desktop 或 Docker CLI 后重试。"
            case .unavailable: "无法访问本机 Docker。请启动 Docker Desktop，或检查本机 Docker 套接字和访问权限。"
            case .timeout: "等待本机 Docker 响应超时。请检查 Docker 和容器状态后重试。"
            case .invalidTarget: "容器名称或 ID 无效。请刷新容器列表后重新选择。"
            case .invalidResponse: "无法识别本机 Docker 返回的容器状态。请检查 Docker 版本后重试。"
            case .start: "Docker 未能启动容器。请检查容器日志和端口占用后重试。"
            case .stop: "Docker 未能停止容器。请检查本机 Docker 和容器状态后重试。"
            }
        }
    }
}
