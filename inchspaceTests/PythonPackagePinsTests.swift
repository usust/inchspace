import XCTest
@testable import inchspace

nonisolated final class PythonPackagePinsTests: XCTestCase {
    private typealias Requirements = PythonPackageRequirements

    private func snapshot(_ packages: [(String, String)]) -> PythonPackageSnapshot {
        PythonPackageSnapshot(environmentID: UUID(), packages: packages.map {
            PythonInstalledPackage(name: $0.0, version: $0.1)
        })
    }

    func testCanonicalSortPreservesExactSpellingsAndRoundTripsThroughTheChecker() async throws {
        let packages = [
            ("Zzz", "1!2.03rc4.post5.dev6+Py3-linux_x86.64"), ("a0", "2b1"),
            ("A..._--x", "01.002.03"), ("Example_Project", "1.00+DEV"), ("a", "2RC1")
        ]
        let source = snapshot(packages)
        let pins = try await Requirements.generate(from: source)
        XCTAssertEqual(pins.environmentID, source.environmentID)
        XCTAssertEqual(pins.snapshotID, source.id)
        XCTAssertEqual(pins.total, packages.count)
        XCTAssertTrue(pins.issues.isEmpty)
        XCTAssertEqual(pins.lines, ["a==2RC1", "A..._--x==01.002.03", "a0==2b1", "Example_Project==1.00+DEV",
                                    "Zzz==1!2.03rc4.post5.dev6+Py3-linux_x86.64"])
        let text = try XCTUnwrap(pins.text)
        XCTAssertEqual(text, pins.lines.joined(separator: "\n") + "\n")
        let reversed = try await Requirements.generate(from: snapshot(packages.reversed()))
        XCTAssertEqual(text, reversed.text)
        let checked = try await Requirements.check(text, against: source, revision: UUID())
        XCTAssertEqual(checked.supportedLineCount, pins.total)
        XCTAssertEqual(checked.unsupportedLineCount, 0)
        XCTAssertEqual(checked.count(), pins.total)
        XCTAssertEqual(checked.count(.same), pins.total)
    }

    func testEmptySnapshotIsValidButHasNoCopyableText() async throws {
        let pins = try await Requirements.generate(from: snapshot([]))
        XCTAssertEqual(pins.total, 0)
        XCTAssertTrue(pins.issues.isEmpty)
        XCTAssertTrue(pins.lines.isEmpty)
        XCTAssertNil(pins.text)
    }

    func testAllCollidingNamesAreReportedInSourceOrderEvenWhenVersionsAreInvalid() async throws {
        let source = snapshot([
            ("Foo_Bar", ""), ("ok", "1"), ("Repeat", "2"), ("foo...---bar", "1"),
            ("Another", "1"), ("Repeat", "2"), ("FOO-BAR", "3"), ("another", "unknown")
        ])
        let pins = try await Requirements.generate(from: source)
        XCTAssertEqual(pins.total, 8)
        XCTAssertEqual(pins.issues.map(\.id), [1, 3, 4, 5, 6, 7, 8])
        XCTAssertTrue(pins.issues.allSatisfy { $0.reason.contains("冲突") })
        XCTAssertTrue(pins.lines.isEmpty)
        XCTAssertNil(pins.text)
    }

    func testInvalidMetadataNeverExposesSourceOrPartialPins() async throws {
        let source = snapshot([
            ("valid-but-private", "1.2.3"), ("--private-option", "1"),
            ("secret-package", "https://user:pass@example.invalid/private"),
            ("embedded\nline", "1"), ("bad\u{202E}name", "1"), ("version", "2\ninserted==3"),
            ("unknown", ""), ("space", " 1"), ("星号", "1"), ("wildcard", "1.*"),
            ("last", "1; private-marker"), ("path", "/private/fixture")
        ])
        let pins = try await Requirements.generate(from: source)
        XCTAssertEqual(pins.issues.map(\.id), Array(2...source.packages.count))
        XCTAssertTrue(pins.issues.allSatisfy { !$0.reason.isEmpty })
        XCTAssertTrue(pins.lines.isEmpty)
        XCTAssertNil(pins.text)
        let description = String(reflecting: pins)
        for token in ["private", "secret-package", "example.invalid", "embedded", "inserted", "星号", "fixture"] {
            XCTAssertFalse(description.contains(token), token)
        }
    }

    func testNameAndVersionByteLimitsAndInvalidNamesDoNotPolluteGrouping() async throws {
        let name = String(repeating: "x", count: 256)
        let version = String(repeating: "1", count: 256)
        let pins = try await Requirements.generate(from: snapshot([(name, version)]))
        XCTAssertEqual(pins.text, "\(name)==\(version)\n")

        // Kelvin sign lowercases to the same key as ASCII K but is not a valid distribution name.
        let invalid = try await Requirements.generate(from: snapshot([
            (name + "x", "1"), ("tooLong", version + "1"), ("\u{212A}it", "1"), ("Kit", "1")
        ]))
        XCTAssertEqual(invalid.issues.map(\.id), [1, 2, 3])
        XCTAssertFalse(invalid.issues.contains { $0.reason.contains("冲突") })
        XCTAssertTrue(invalid.lines.isEmpty)
        XCTAssertNil(invalid.text)
    }

    func testLineLimitAppliesBeforeDeduplicationOrValidation() async throws {
        var packages = (0..<Requirements.lineLimit).map { ("p\($0)", "1") }
        let source = snapshot(packages)
        let pins = try await Requirements.generate(from: source)
        XCTAssertEqual(pins.lines.count, Requirements.lineLimit)
        let text = try XCTUnwrap(pins.text)
        let checked = try await Requirements.check(text, against: source, revision: UUID())
        XCTAssertEqual(checked.count(.same), Requirements.lineLimit)

        packages.append(("p0", "invalid-private-version"))
        do {
            _ = try await Requirements.generate(from: snapshot(packages))
            XCTFail("Too many packages were accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("1 万行"))
            XCTAssertFalse(error.localizedDescription.contains("private"))
        }
    }

    func testByteLimitIncludesFinalLineFeed() async throws {
        // 255-byte name + '==' + 254-byte version + LF = 512 bytes per line.
        let suffix = String(repeating: "x", count: 250)
        let version = String(repeating: "1", count: 254)
        var packages = (0..<(Requirements.byteLimit / 512)).map { ("p\($0 + 1000)\(suffix)", version) }
        let pins = try await Requirements.generate(from: snapshot(packages))
        let text = try XCTUnwrap(pins.text)
        XCTAssertEqual(text.utf8.count, Requirements.byteLimit)
        XCTAssertTrue(text.hasSuffix("\n"))

        packages[0].1 += "1"
        do {
            _ = try await Requirements.generate(from: snapshot(packages))
            XCTFail("The final LF must count towards the generated byte limit")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("2 MiB"))
            XCTAssertFalse(error.localizedDescription.contains(suffix))
        }
    }

    func testCancelledGenerationCannotReturnPinsEvenForAnEmptySnapshot() async throws {
        for source in [snapshot([]), snapshot((0..<Requirements.lineLimit).map { ("p\($0)", "1") })] {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await Requirements.generate(from: source)
            }
            do {
                _ = try await task.value
                XCTFail("Cancelled generation returned a result")
            } catch is CancellationError {}
        }
    }
}
