import Foundation

nonisolated struct PetWorkflowRun: Decodable, Sendable {
    let databaseId: Int64
    let attempt: Int
    let status: String
    let conclusion: String?
    let updatedAt: Date

    var key: String { "\(databaseId)/\(attempt)" }
    var completed: Bool { status == "completed" && databaseId > 0 && attempt > 0 }
    var result: String {
        switch conclusion {
        case "success": "成功"
        case "failure": "失败"
        case "cancelled": "已取消"
        case "timed_out": "超时"
        case "skipped": "已跳过"
        default: "已结束"
        }
    }
}

nonisolated struct PetContainerState: Equatable, Sendable {
    let status: String
    let code: Int
    let oom: Bool
    let finished: String
    var failed: Bool { ["dead", "exited"].contains(status) && (code != 0 || oom || status == "dead") }

    init(_ data: Data, name: String) throws {
        let fields = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: "\t")
        guard fields.count == 5, fields[0] == "/" + name,
              let code = Int(fields[2]), let oom = Bool(String(fields[3])) else { throw CocoaError(.fileReadCorruptFile) }
        status = String(fields[1])
        self.code = code
        self.oom = oom
        finished = String(fields[4])
    }
}

nonisolated enum PetDeveloperSample: Sendable {
    case git(URL, dirty: Bool)
    case docker(PetContainerState)
    case actions([PetWorkflowRun])
}

/// No shell or environment inherited from the user's terminal. Only the GitHub client uses the network.
nonisolated enum PetDeveloperCLI {
    static func read(_ target: PetDeveloperTarget) async throws -> PetDeveloperSample {
        let token = CancellableProcess()
        return try await withTaskCancellationHandler {
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                token.cancel()
            }
            defer { timeout.cancel() }
            return try await Task.detached(priority: .utility) {
                switch target {
                case .git(let bookmark):
                    let project = try SecurityScopedBookmarkService.resolve(bookmark)
                    let access = project.startAccessingSecurityScopedResource()
                    defer { if access { project.stopAccessingSecurityScopedResource() } }
                    guard PetDeveloperTarget.isLocalProject(project) else { throw CocoaError(.fileNoSuchFile) }
                    // The /usr/bin/git stub can launch a system-wide developer tools installer.
                    let paths = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
                                 "/Applications/Xcode.app/Contents/Developer/usr/bin/git", "/usr/bin/git"]
                    let output = try run(paths, ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                        "-C", project.path, "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=all", "--no-renames"],
                                         token: token, discardNames: true)
                    return PetDeveloperSample.git(project, dirty: !output.isEmpty)
                case .docker(let name):
                    let socket = [NSHomeDirectory() + "/.docker/run/docker.sock", "/var/run/docker.sock"].first {
                        FileManager.default.fileExists(atPath: $0)
                    }
                    guard let socket else { throw CocoaError(.fileNoSuchFile) }
                    // Never request a full inspect document, which can include environment values.
                    let format = "{{.Name}}\t{{.State.Status}}\t{{.State.ExitCode}}\t{{.State.OOMKilled}}\t{{.State.FinishedAt}}"
                    let output = try run(["/Applications/Docker.app/Contents/Resources/bin/docker", "/opt/homebrew/bin/docker", "/usr/local/bin/docker"],
                                         ["--host", "unix://" + socket, "container", "inspect", "--format", format, name], token: token)
                    return .docker(try PetContainerState(output, name: name))
                case .actions(let repository):
                    let output = try run(["/opt/homebrew/bin/gh", "/usr/local/bin/gh"],
                                         ["run", "list", "--repo", "github.com/" + repository, "--limit", "20", "--json",
                                          "databaseId,attempt,status,conclusion,updatedAt"], token: token)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    return .actions(try decoder.decode([PetWorkflowRun].self, from: output))
                }
            }.value
        } onCancel: { token.cancel() }
    }

    private static func run(_ paths: [String], _ arguments: [String], token: CancellableProcess, discardNames: Bool = false) throws -> Data {
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw CocoaError(.fileNoSuchFile) }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = arguments
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
                               "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1",
                               "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        try token.launch(process)
        defer { token.cancel() }
        var data = Data()
        while let part = try pipe.fileHandleForReading.read(upToCount: 16_384), !part.isEmpty {
            if discardNames {
                if data.isEmpty { data.append(1) }
            } else {
                guard data.count + part.count <= 524_288 else { throw CocoaError(.fileReadTooLarge) }
                data.append(part)
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return data
    }
}
