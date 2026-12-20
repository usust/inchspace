import Foundation
import XCTest
@testable import inchspace

@MainActor
final class BitwardenCLITests: XCTestCase {
    private let id = "00000000-0000-4000-8000-0000000000ab"
    private let token = Data(repeating: 42, count: 32).base64EncodedString()
    private var item: String {
        #"{"type":1,"id":"\#(id)","name":"Demo","revisionDate":"rev1","reprompt":0,"viewPassword":true,"login":{"username":"user","password":" fixture-only ","uris":[{"uri":"https://example.test/path?q=private"}]}}"#
    }

    // No installed bw, inherited login profile, real network, or user vault is involved.
    private func fixture(_ script: String) throws -> BitwardenLoginConfiguration {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let executable = root.appending(path: "mock-cli")
        let source = """
        #!/bin/sh
        set -eu
        [ -z "${USER+x}${HOME+x}${NODE_OPTIONS+x}${BW_PASSWORD+x}" ]
        cd "$BITWARDENCLI_APPDATA_DIR"
        \(script)
        """
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return .init(executable: executable, environment: ["PATH": "/usr/bin:/bin", "BITWARDENCLI_APPDATA_DIR": root.path])
    }

    private func expect<T>(_ expected: BitwardenError, file: StaticString = #filePath, line: UInt = #line,
                           _ operation: () async throws -> T) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? BitwardenError, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("fixture-only"), file: file, line: line)
        }
    }

    func testIsolatedLoginUnlockSelectionAndLock() async throws {
        let configuration = try fixture("""
        case "$1" in
            list|get|sync) [ "$BW_SESSION" = '\(token)' ] ;;
            *) [ -z "${BW_SESSION+x}" ] ;;
        esac
        case "$*" in
            'status --nointeraction')
                if [ -f configured ]; then
                    echo '{"status":"unlocked","userEmail":"demo@example.test","serverUrl":"https://example.test"}'
                else echo '{"status":"unauthenticated"}'; fi ;;
            'config server https://example.test --quiet --nointeraction') : > configured ;;
            'unlock --raw --passwordfile /dev/stdin --nointeraction')
                IFS= read -r input
                [ "$input" = ' fake master $ input ' ]
                echo '\(token)' ;;
            'sync --quiet --nointeraction') : ;;
            'list items --search=demo --raw --nointeraction')
                [ "$#" = 4 ] && [ "$3" = '--search=demo --raw' ] || exit 1
                echo '[\(item)]' ;;
            'get item \(id) --nointeraction') echo '\(item)' ;;
            'lock --quiet --nointeraction') : > locked ;;
            'logout --quiet --nointeraction') [ -f locked ] ;;
            *) exit 1 ;;
        esac
        """)
        let cli = BitwardenCLI { configuration }
        let unloaded = try await cli.account()
        XCTAssertNil(unloaded)
        for server in ["http://example.test", "https://u:p@example.test", "https://example.test?a", "https://example.test#b"] {
            await expect(.invalidServer) { try await cli.prepareLogin(server: server) }
        }
        let login = try await cli.prepareLogin(server: "https://example.test")
        XCTAssertEqual(login, configuration)
        let account = try await cli.account()
        XCTAssertEqual(account, BitwardenAccount(email: "demo@example.test", server: "https://example.test"))
        await expect(.locked) { try await cli.search("demo") }
        try await cli.unlock(" fake master $ input ")
        try await cli.sync()
        let results = try await cli.search("  demo --raw  ")
        let selected = try XCTUnwrap(results.first)
        XCTAssertEqual(results, [.init(id: try XCTUnwrap(UUID(uuidString: id)), name: "Demo", username: "user",
                                       host: "example.test", revision: "rev1", restricted: false,
                                       website: URL(string: "https://example.test"))])
        XCTAssertFalse(String(reflecting: results).contains("fixture-only"))
        let password = try await cli.password(for: selected)
        XCTAssertEqual(password, " fixture-only ")
        cli.lock()
        await expect(.locked) { try await cli.password(for: selected) }
        try await cli.logout()
    }

    func testWebsiteUsesOnlyTheDisplayedSavedHTTPSOrigin() async throws {
        func login(_ uris: [String]) async throws -> BitwardenLogin {
            let replacement = uris.map { ["uri": $0] }
            let encoded = String(decoding: try JSONEncoder().encode(replacement), as: UTF8.self)
            let json = item.replacingOccurrences(of: #"[{"uri":"https://example.test/path?q=private"}]"#, with: encoded)
            let matches = try await BitwardenItems.matches(in: Data("[\(json)]".utf8))
            return try XCTUnwrap(matches.first)
        }

        let saved = try await login(["https://example.test:8443/login/private?token=test#fragment", "https://other.test"])
        XCTAssertEqual(saved.host, "example.test")
        XCTAssertEqual(saved.website?.absoluteString, "https://example.test:8443")
        XCTAssertFalse(String(reflecting: saved).contains("private"))

        for uri in ["http://example.test", "androidapp://example.test", "file:///example.test", "//example.test",
                    "https://user@example.test", "https://user:secret@example.test", "https://",
                    "https://example..test", "https://bad host.test", "https://example.test:65536"] {
            let result = try await login([uri])
            XCTAssertNil(result.website, uri)
        }
        let mixed = try await login(["http://example.test", "https://other.test"])
        XCTAssertEqual(mixed.host, "example.test")
        XCTAssertNil(mixed.website)
    }

    func testInvalidAndExpiredSessionsAndSanitizedFailures() async throws {
        let configuration = try fixture("""
        case "$1" in
            status) echo '{"status":"locked","userEmail":"demo@example.test"}' ;;
            unlock) IFS= read -r input
                case "$input" in
                    bad) echo fixture-only; echo fixture-only >&2; exit 1 ;;
                    invalid) echo fixture-only ;;
                    ok) echo '\(token)' ;;
                esac ;;
            list) echo fixture-only >&2; exit 1 ;;
        esac
        """)
        let cli = BitwardenCLI { configuration }
        _ = try await cli.account()
        await expect(.unlock) { try await cli.unlock("bad") }
        await expect(.invalidResponse) { try await cli.unlock("invalid") }
        await expect(.locked) { try await cli.sync() }
        await expect(.invalidInput) { try await cli.unlock("a\nb") }
        await expect(.invalidInput) { try await cli.search("  ") }
        try await cli.unlock("ok")
        await expect(.locked) { try await cli.search("expired") }
        await expect(.locked) { try await cli.sync() }
        cli.lock()
        try await cli.logout()
    }

    func testOfficialItemWithoutViewPasswordHonorsRedaction() async throws {
        let login = item.replacingOccurrences(of: #""viewPassword":true,"#, with: "")
        let results = try await BitwardenItems.matches(in: Data("[\(login)]".utf8))
        let selected = try XCTUnwrap(results.first)
        XCTAssertFalse(selected.restricted)
        XCTAssertEqual(try BitwardenItems.password(in: Data(login.utf8), matching: selected), " fixture-only ")
        let redacted = login.replacingOccurrences(of: #"" fixture-only ""#, with: "null")
        await expect(.noPassword) { try BitwardenItems.password(in: Data(redacted.utf8), matching: selected) }
    }

    func testRestrictedChangedDeletedOrAmbiguousItemsNeverReturnAPassword() async throws {
        let results = try await BitwardenItems.matches(in: Data("[\(item)]".utf8))
        let selected = try XCTUnwrap(results.first)
        for (before, after, failure) in [
            (#""reprompt":0"#, #""reprompt":1"#, BitwardenError.restricted),
            (#""viewPassword":true"#, #""viewPassword":false"#, .restricted),
            (#""reprompt":0,"#, "", .restricted),
            ("rev1", "rev2", .changed), ("example.test", "other.test", .changed), ("https://", "http://", .changed),
            (#""type":1"#, #""type":2"#, .changed), (" fixture-only ", "", .noPassword)
        ] {
            let updated = item.replacingOccurrences(of: before, with: after)
            await expect(failure) { try BitwardenItems.password(in: Data(updated.utf8), matching: selected) }
        }
        for field in ["deletedDate", "archivedDate"] {
            let removed = item.replacingOccurrences(of: "revisionDate", with: field)
            let matches = try await BitwardenItems.matches(in: Data("[\(removed)]".utf8))
            XCTAssertTrue(matches.isEmpty)
            await expect(.changed) { try BitwardenItems.password(in: Data(removed.utf8), matching: selected) }
        }
        for malformed in ["fixture-only", "[\(item),\(item)]"] {
            await expect(.invalidResponse) { try await BitwardenItems.matches(in: Data(malformed.utf8)) }
        }
    }

    func testProcessLimitsAndCancellation() async throws {
        let configuration = try fixture("""
        if [ "$1" = output ]; then echo fixture-only; exit 0; fi
        : > "$1"
        exec /bin/sleep 5
        """)
        await expect(.tooLarge) { try await BitwardenProcess(configuration: configuration, outputLimit: 5).run(["output"]) }
        await expect(.timeout) { try await BitwardenProcess(configuration: configuration, timeout: .milliseconds(80)).run(["slow"]) }
        let running = Task { try await BitwardenProcess(configuration: configuration).run(["cancel"]) }
        defer { running.cancel() }
        let marker = configuration.executable.deletingLastPathComponent().appending(path: "cancel")
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        running.cancel()
        do { _ = try await running.value; XCTFail("Cancelled command returned data") }
        catch is CancellationError {}
    }
}
