import Darwin
import Foundation

/// The interactive login and the short-lived clients share only this app's CLI profile.
/// In particular, never inherit a terminal session, Node startup hooks, or Runner variables.
nonisolated struct BitwardenLoginConfiguration: Equatable, Sendable {
    let executable: URL
    let environment: [String: String]

    private static let directories = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]

    static func installed() throws -> Self {
        let manager = FileManager.default
        guard let executable = directories.map({ URL(filePath: $0).appending(path: "bw") })
            .first(where: { manager.isExecutableFile(atPath: $0.path) }) else { throw BitwardenError.notInstalled }
        let profile = URL.applicationSupportDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "vip.lylab.inchspace").appending(path: "BitwardenCLI")
        try manager.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A previous installation may have created this directory with broader permissions.
        // Keep the CLI profile private before any account state is read or written.
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: profile.path)
        return Self(executable: executable, environment: [
            "BITWARDENCLI_APPDATA_DIR": profile.path, "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8",
            "PATH": (["/usr/bin", "/bin", "/usr/sbin", "/sbin"] + directories).joined(separator: ":")
        ])
    }
}

/// No shell, command history, log streaming or inherited stdin. An unlock uses a pipe, never
/// an argument, a temporary file, or a shared environment variable for the master password.
nonisolated struct BitwardenProcess: Sendable {
    let configuration: BitwardenLoginConfiguration
    var timeout: Duration = .seconds(30)
    var outputLimit = 8 * 1024 * 1024

    @concurrent func run(_ arguments: [String], session: String? = nil, input: String? = nil) async throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = configuration.executable
        process.currentDirectoryURL = URL(filePath: "/")
        process.arguments = arguments + ["--nointeraction"]
        var environment = configuration.environment
        environment["BW_SESSION"] = session
        process.environment = environment
        let stdout = Pipe(), stdin = Pipe()
        let reader = stdout.fileHandleForReading
        let writer = stdin.fileHandleForWriting
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        defer {
            try? reader.close()
            try? writer.close()
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw BitwardenError.command }
        // Bound the one synchronous pipe write well below the capacity of a fresh pipe.
        if let input, input.isEmpty || input.utf8.count > 4096 || input.contains(where: \.isNewline) {
            throw BitwardenError.invalidInput
        }
        do {
            try process.run()
            if let input { try writer.write(contentsOf: Data((input + "\n").utf8)) }
            try writer.close()
        } catch { throw BitwardenError.command }

        let deadline = ContinuousClock.now + timeout
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw BitwardenError.timeout }
            let count = Darwin.read(reader.fileDescriptor, &bytes, bytes.count)
            if count > 0 {
                guard data.count + count <= outputLimit else { throw BitwardenError.tooLarge }
                data.append(contentsOf: bytes.prefix(count))
            } else if count == 0, !process.isRunning {
                guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw BitwardenError.command }
                return data
            } else if count < 0, errno != EAGAIN, errno != EINTR {
                throw BitwardenError.command
            } else {
                try await Task.sleep(for: .milliseconds(15))
            }
        }
    }
}
