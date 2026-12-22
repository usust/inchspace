import Foundation
import Testing
@testable import inchspace

struct OpenSSHProcessTests {
    @Test func fullDuplexInputLargerThanPipeCapacity() async throws {
        let input = Data(repeating: 0x61, count: 512 * 1024)
        let result = try await OpenSSHProcess.run(executable: "/bin/cat", arguments: [], input: input, timeout: .seconds(5))
        #expect(result.status == 0)
        #expect(Data(result.output.utf8) == input)
    }

    @Test func cancellationReachesChildEvenWithoutAnExplicitToken() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let task = Task {
            try await OpenSSHProcess.run(executable: "/bin/sh", arguments: ["-c",
                "trap '' TERM; sleep 20 & echo $! > \"$1\"; wait", "sh", file.path], timeout: .seconds(5))
        }
        defer { task.cancel() }
        var child: Int32?
        for _ in 0..<200 {
            if let line = try? String(contentsOf: file, encoding: .utf8), line.hasSuffix("\n") {
                child = Int32(line.dropLast())
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pid = try #require(child)
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        for _ in 0..<60 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kill(pid, 0) == -1)
        #expect(start.duration(to: .now) < .seconds(3))
    }

    @Test func outputLimitAndTimeoutDoNotReportSuccess() async throws {
        do {
            _ = try await OpenSSHProcess.run(executable: "/bin/echo", arguments: ["hello"], outputLimit: 3)
            Issue.record("Oversized output should be rejected")
        } catch RemoteFileError.processFailed(let message) { #expect(message.contains("输出过大")) }
        let token = CancellableProcess()
        do {
            _ = try await OpenSSHProcess.run(executable: "/bin/sleep", arguments: ["5"], cancellation: token, timeout: .milliseconds(30))
            Issue.record("A sleeping command should time out")
        } catch RemoteFileError.timeout {}
        let cleanup = try await OpenSSHProcess.run(executable: "/bin/echo", arguments: ["cleanup"], cancellation: token)
        #expect(cleanup.output == "cleanup\n")
    }

    @Test func configurationOptionPreservesPathsContainingSpaces() async throws {
        let knownHostsPath = "/tmp/Application Support/inchspace/known_hosts"
        let controlPath = "/tmp/Application Support/inchspace/Control/ssh-%C"

        let result = try await OpenSSHProcess.run(
            executable: "/usr/bin/ssh",
            arguments: [
                "-G",
                "-o", OpenSSHProcess.configurationOption(
                    "UserKnownHostsFile",
                    value: knownHostsPath
                ),
                "-o", OpenSSHProcess.configurationOption(
                    "ControlPath",
                    value: controlPath
                ),
                "example.invalid",
            ]
        )

        #expect(result.status == 0)
        #expect(result.output.contains("userknownhostsfile \(knownHostsPath)"))
        #expect(result.output.contains("controlpath /tmp/Application Support/inchspace/Control/ssh-"))
        #expect(!result.output.contains("extra arguments at end of line"))
    }
}
