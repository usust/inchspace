import Foundation
import Testing
@testable import inchspace

struct ProjectDockerClientTests {
    private let id = String(repeating: "a", count: 64)
    private let startedAt = "2026-12-23T03:04:05.123456789Z"

    private func client(_ execute: @escaping @Sendable ([String], Duration) throws -> ProcessResult) -> LocalProjectDockerClient {
        LocalProjectDockerClient(locate: { ("/fake/docker", "/fake/run/docker.sock") }) { path, arguments, environment, timeout in
            #expect(path == "/fake/docker")
            #expect(Array(arguments.prefix(3)) == ["--host", "unix:///fake/run/docker.sock", "container"])
            #expect(environment == ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "DOCKER_CONFIG": "/var/empty", "LC_ALL": "C"])
            return try execute(Array(arguments.dropFirst(3)), timeout)
        }
    }

    @Test func listsAllContainersByPrimaryNameUsingOnlyStatusFields() async throws {
        let redis = id, database = String(repeating: "b", count: 64)
        let docker = client { args, timeout in
            #expect(args == ["ls", "--all", "--no-trunc", "--format", "{{.ID}}\t{{.Names}}\t{{.State}}"])
            #expect(timeout == .seconds(5))
            return .init(status: 0, output: "\(redis)\tweb/cache,redis\trunning\n\(database)\tdb_1\texited\n")
        }
        let rows = try await docker.list()
        #expect(rows.map(\.name) == ["db_1", "redis"])
        #expect(rows.map(\.id) == [database, redis])
        #expect(rows.map(\.state) == ["exited", "running"])
    }

    @Test func inspectPreservesExactIdentityStartTimeAndOptionalHealth() async throws {
        let id = self.id, startedAt = self.startedAt
        for health in ["", "none", "starting", "healthy", "unhealthy"] {
            let docker = client { args, timeout in
                let format = "{{.Id}}\t{{.Name}}\t{{.State.Status}}\t{{with index .State \"Health\"}}{{.Status}}{{end}}" +
                    "\t{{.State.StartedAt}}\t{{json .HostConfig.AutoRemove}}"
                #expect(args == ["inspect", "--format", format, "demo-api_1.2"])
                #expect(timeout == .seconds(5))
                return .init(status: 0, output: "\(id)\t/demo-api_1.2\trunning\t\(health)\t\(startedAt)\tfalse\n")
            }
            let row = try await docker.inspect("demo-api_1.2")
            #expect(row == .init(id: id, name: "demo-api_1.2", state: "running",
                                 health: ["", "none"].contains(health) ? nil : health, startedAt: startedAt))
        }
    }

    @Test func requiresAnExplicitBooleanForAutomaticRemoval() async throws {
        let prefix = "\(id)\t/redis\tcreated\t\t\(startedAt)"
        for value in [true, false] {
            let docker = client { _, _ in .init(status: 0, output: "\(prefix)\t\(value)\n") }
            #expect(try await docker.inspect("redis")?.autoRemove == value)
        }
        for suffix in ["", "\t", "\t0", "\tFALSE", "\t\"false\"", "\tnull", "\ttrue\textra"] {
            let docker = client { _, _ in .init(status: 0, output: prefix + suffix) }
            await #expect(throws: (any Error).self) { try await docker.inspect("redis") }
        }
    }

    @Test func missingContainersAndIDPrefixesDoNotResolveToOtherNames() async throws {
        let id = self.id, startedAt = self.startedAt
        let docker = client { args, _ in
            if args.last == "absent" { return .init(status: 1, output: "\nError response from daemon: No such container: absent\n") }
            return .init(status: 0, output: "\(id)\t/redis\trunning\t\t\(startedAt)\tfalse\n")
        }
        #expect(try await docker.inspect("absent") == nil)
        #expect(try await docker.inspect("aaaa") == nil)
        #expect(try await docker.inspect(id)?.name == "redis")
    }

    @Test func rejectsInvalidIdentifiersBeforeInvokingDocker() async throws {
        let docker = client { _, _ in
            Issue.record("不应执行 Docker 命令")
            return .init(status: 0, output: "")
        }
        for invalid in ["", "--all", "/redis", "a/b", "db;echo", "x y", "db\n", "api\t1", "$(echo)"] {
            #expect(!ProjectDockerContainer.isValidName(invalid))
            await #expect(throws: (any Error).self) { try await docker.inspect(invalid) }
        }
        for invalid in ["redis", "--all", "aabbccdd1234", id + "f", String(repeating: "z", count: 64)] {
            await #expect(throws: (any Error).self) { try await docker.start(invalid) }
            await #expect(throws: (any Error).self) { try await docker.stop(invalid) }
        }
    }

    @Test func onlyStartsAndStopsTheSpecifiedFullID() async throws {
        let id = self.id
        for action in ["start", "stop"] {
            let docker = client { args, timeout in
                #expect(args == [action, id])
                #expect(timeout == .seconds(15))
                return .init(status: 0, output: id + "\n")
            }
            if action == "start" { try await docker.start(id) } else { try await docker.stop(id) }
        }
    }

    @Test func refusesMalformedOrAmbiguousResponsesAndHidesRawDiagnostics() async throws {
        for output in ["short\tredis\trunning", "\(id)\tredis\trunning\n\(id)\tother\texited"] {
            let docker = client { _, _ in .init(status: 0, output: output) }
            await #expect(throws: (any Error).self) { try await docker.list() }
        }
        for output in ["\(id)\t/redis\trunning\t\t\tfalse", "\(id)\t/redis\trunning\tunknown\t\(startedAt)\tfalse"] {
            let docker = client { _, _ in .init(status: 0, output: output) }
            await #expect(throws: (any Error).self) { try await docker.inspect("redis") }
        }
        let docker = client { _, _ in .init(status: 1, output: "connection failed: private-data") }
        let error = await #expect(throws: (any Error).self) { try await docker.inspect("redis") }
        #expect(error?.localizedDescription.contains("Docker") == true)
        #expect(error?.localizedDescription.contains("private-data") == false)
        await #expect(throws: (any Error).self) { try await docker.start(id) }
        await #expect(throws: (any Error).self) { try await docker.stop(id) }
        let timeout = client { _, _ in throw RemoteFileError.timeout }
        let failure = await #expect(throws: (any Error).self) { try await timeout.list() }
        #expect(failure?.localizedDescription.contains("超时") == true)
        let cancelled = client { _, _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { try await cancelled.list() }
    }
}
