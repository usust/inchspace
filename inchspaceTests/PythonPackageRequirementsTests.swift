import XCTest
@testable import inchspace

nonisolated final class PythonPackageRequirementsTests: XCTestCase {
    private let environmentID = UUID()

    private func snapshot(_ packages: [(String, String)], id: UUID = UUID()) -> PythonPackageSnapshot {
        PythonPackageSnapshot(id: id, environmentID: environmentID,
                              packages: packages.map { PythonInstalledPackage(name: $0.0, version: $0.1) })
    }

    private func check(_ text: String, against snapshot: PythonPackageSnapshot? = nil,
                       revision: UUID = UUID()) async throws -> PythonPackageRequirements.Report {
        try await PythonPackageRequirements.check(text, against: snapshot ?? self.snapshot([]), revision: revision)
    }

    private func rows(_ report: PythonPackageRequirements.Report,
                      filter: PythonPackageRequirements.Filter = .all,
                      query: String = "") async throws -> [PythonPackageRequirements.Row] {
        try await report.page(0, filter: filter, query: query).rows
    }

    func testPEP503DuplicatesMergeAndCompareExactVersionText() async throws {
        let current = snapshot([("Foo-Bar", "1.0"), ("Requests", "2.0"), ("Extra", "9")])
        let report = try await check("\u{FEFF} Foo_Bar==1.0\r\n# comment\r\nfoo.bar==1.0\nRequests==2.0\nMissing==1.0\r\n",
                                     against: current)
        XCTAssertEqual(report.supportedLineCount, 4)
        XCTAssertEqual(report.unsupportedLineCount, 0)
        XCTAssertEqual(report.count(.same), 2)
        XCTAssertEqual(report.count(.missing), 1)
        XCTAssertEqual(report.count(.extra), 1)
        let same = try await rows(report, filter: .same)
        XCTAssertEqual(same.first?.lines, [1, 3])
        let differentRows = try await rows(report, filter: .different)
        XCTAssertEqual(differentRows.count, 0)

        let exact = try await check("foo==1.0", against: snapshot([("foo", "1.0.0")]))
        XCTAssertEqual(exact.count(.different), 1)
        XCTAssertEqual(exact.count(.same), 0)
    }

    func testRequirementAndEnvironmentNameCollisionsAreConflicts() async throws {
        let requirementConflict = try await check("Foo_Bar==1.0\nfoo.bar==2.0\n")
        XCTAssertEqual(requirementConflict.count(.conflict), 1)
        let conflictRows = try await rows(requirementConflict, filter: .conflict)
        XCTAssertEqual(conflictRows.first?.lines, [1, 2])

        let installedConflict = try await check("Foo_Bar==1.0",
                                                against: snapshot([("Foo-Bar", "1.0"), ("foo.bar", "1.0")]))
        XCTAssertEqual(installedConflict.count(.conflict), 1)
        XCTAssertEqual(installedConflict.count(.same), 0)
    }

    func testUnsupportedLinesKeepOnlySafeReasonsAndPhysicalLineNumbers() async throws {
        let text = "requests>=1\n--index-url https://user:pass@example.invalid/private\nfoo==1.0 # secret\n"
        let report = try await check(text)
        XCTAssertEqual(report.supportedLineCount, 0)
        XCTAssertEqual(report.unsupportedLineCount, 3)
        XCTAssertEqual(report.count(.extra), 0)
        let unsupported = try await rows(report, filter: .unsupported)
        XCTAssertEqual(unsupported.map(\.lines), [[1], [2], [3]])
        let userMatches = try await report.page(0, filter: .all, query: "user")
        let hostMatches = try await report.page(0, filter: .all, query: "example.invalid")
        XCTAssertEqual(userMatches.count, 0)
        XCTAssertEqual(hostMatches.count, 0)
        XCTAssertTrue(unsupported.allSatisfy { !$0.title.contains("requests") && !$0.title.contains("https") })
    }

    func testUnknownInstalledMetadataIsNeverSameDifferentOrExtra() async throws {
        let current = snapshot([("safe", "not-a-version"), ("evil\nname", "https://secret.invalid/token")])
        let report = try await check("safe==1.0\n", against: current)
        XCTAssertEqual(report.count(.unsupported), 2)
        XCTAssertEqual(report.count(.same) + report.count(.different) + report.count(.extra), 0)
        let all = try await rows(report)
        let text = all.map { [$0.title, $0.required, $0.installed, $0.reason].compactMap { $0 }.joined() }.joined()
        XCTAssertFalse(text.contains("not-a-version"))
        XCTAssertFalse(text.contains("secret.invalid"))
        XCTAssertFalse(text.contains("evil\nname"))
    }

    func testEmptyOrEntirelyUnsupportedInputDoesNotEvaluateEnvironmentExtras() async throws {
        let current = snapshot([("extra", "1.0")])
        let empty = try await check("\n # only a comment\r\n", against: current)
        XCTAssertEqual(empty.supportedLineCount, 0)
        XCTAssertEqual(empty.count(), 0)
        let unsupported = try await check("-r https://example.invalid/requirements.txt", against: current)
        XCTAssertEqual(unsupported.count(.unsupported), 1)
        XCTAssertEqual(unsupported.count(.extra), 0)
    }

    func testInputLimitsAndCancellationAreBounded() async throws {
        let tooLarge = String(repeating: "a", count: PythonPackageRequirements.byteLimit + 1)
        do {
            _ = try await check(tooLarge)
            XCTFail("Oversized requirements were accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("2 MiB"))
        }
        let tooManyLines = String(repeating: "foo==1\n", count: PythonPackageRequirements.lineLimit + 1)
        do {
            _ = try await check(tooManyLines)
            XCTFail("Too many requirement lines were accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("1 万行"))
        }
        let emptySnapshot = snapshot([])
        let task = Task {
            try await PythonPackageRequirements.check(String(repeating: "foo==1\n", count: 10_000),
                                                      against: emptySnapshot, revision: UUID())
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled requirements check returned a report")
        } catch is CancellationError {
        }
    }

    func testReportIsBoundToEnvironmentSnapshotAndRevision() async throws {
        let id = UUID()
        let revision = UUID()
        let current = snapshot([("foo", "1")], id: id)
        let report = try await check("foo==1", against: current, revision: revision)
        XCTAssertTrue(report.matches(current, revision: revision))
        XCTAssertFalse(report.matches(snapshot([("foo", "1")], id: UUID()), revision: revision))
        XCTAssertFalse(report.matches(current, revision: UUID()))
        let otherEnvironment = PythonPackageSnapshot(id: id, environmentID: UUID(), packages: [])
        XCTAssertFalse(report.matches(otherEnvironment, revision: revision))
    }

    func testPhysicalLineSemanticsDoNotCreatePhantomTrailingRecords() async throws {
        let current = snapshot([("Foo.Bar", "1.00"), ("other", "3")])
        let text = "\u{FEFF}\t# note\r\n\t\rFoo_Bar == 1.00\rfoo-bar==1.00\n"
        let report = try await check(text)
        let actual = try await check(text, against: current)
        XCTAssertEqual(actual.supportedLineCount, 2)
        XCTAssertEqual(actual.unsupportedLineCount, 0)
        XCTAssertEqual(actual.count(), 2)
        let sameRows = try await rows(actual, filter: .same)
        let extraRows = try await rows(actual, filter: .extra)
        XCTAssertEqual(sameRows.first?.lines, [3, 4])
        XCTAssertEqual(extraRows.first?.title, "other")
        XCTAssertEqual(report.count(.missing), 1)
    }

    func testBackslashContinuationMarksTheFollowingPhysicalLineUnsupported() async throws {
        let input = "first==1.0\\\nsecond==2.0\nthird==3.0\\\r\nfourth==4.0\r\nfifth==5.0"
        let report = try await check(input, against: snapshot([("second", "2.0"), ("fifth", "5.0")]))
        XCTAssertEqual(report.supportedLineCount, 1)
        XCTAssertEqual(report.unsupportedLineCount, 4)
        XCTAssertEqual(report.count(.unsupported), 4)
        let unsupportedRows = try await rows(report, filter: .unsupported)
        XCTAssertEqual(unsupportedRows.map(\.lines), [[1], [2], [3], [4]])
        XCTAssertEqual(report.count(.same), 1)
        XCTAssertEqual(report.count(.missing), 0)
        let secondRows = try await report.page(0, filter: .all, query: "second")
        XCTAssertEqual(secondRows.rows.map(\.kind), [.extra])
        XCTAssertTrue(secondRows.rows.first?.lines.isEmpty == true)
    }

    func testBlankOrCommentEndsContinuationAndThirdLineIsIndependent() async throws {
        for middle in ["", " \t ", "  # comment", "# note \\"] {
            let report = try await check("one==1\\\r\n\(middle)\rthree==3\n", against: snapshot([("Three", "3")]))
            XCTAssertEqual(report.supportedLineCount, 1)
            XCTAssertEqual(report.unsupportedLineCount, 1)
            let items = try await rows(report)
            XCTAssertEqual(items.map(\.kind), [.unsupported, .same])
            XCTAssertEqual(items.map(\.lines), [[1], [3]])
        }
        let chain = try await check("one==1\\\ntwo==2\\\nthree==3\rfour==4")
        let items = try await rows(chain)
        XCTAssertEqual(items.map(\.kind), [.unsupported, .unsupported, .unsupported, .missing])
        XCTAssertEqual(items.map(\.lines), [[1], [2], [3], [4]])
    }

    func testLongInvalidLineAtTheByteLimitUsesOnlyAGenericReasonAndNoSourceText() async throws {
        let text = String(repeating: "x", count: PythonPackageRequirements.byteLimit - 1) + "@"
        let report = try await check(text, against: snapshot([("extra", "1")]))
        let invalid = try await rows(report)
        XCTAssertEqual(invalid.map(\.kind), [.unsupported])
        XCTAssertEqual(invalid.first?.lines, [1])
        XCTAssertTrue(invalid.first?.reason?.contains("名称==版本") == true)
        XCTAssertNil(invalid.first?.required)
        let hidden = try await rows(report, query: "xxx")
        XCTAssertTrue(hidden.isEmpty)
        let prefix = String(repeating: "\r\n", count: PythonPackageRequirements.lineLimit - 1)
        let atLimit = try await check(prefix + "ok==1\r\n")
        let accepted = try await rows(atLimit)
        XCTAssertEqual(accepted.map(\.lines), [[PythonPackageRequirements.lineLimit]])
    }

    func testUnsupportedFormsNeverEchoInputAndDoNotTurnEnvironmentIntoExtras() async throws {
        let lines = [
            "-r /private/secret/requirements.txt",
            "pkg @ https://user:pass@example.invalid/private/pkg",
            "pkg[extra]==1.0",
            "pkg>=1.0",
            "pkg==1.*",
            "pkg==1.0 ; python_version<'4'",
            "pkg==1.0 # comment containing token-secret",
            "git+ssh://example.invalid/private",
            "pkg==1.0 --hash=sha256:private"
        ]
        let report = try await check(lines.joined(separator: "\r\n"), against: snapshot([("installed", "1.0")]))
        XCTAssertEqual(report.supportedLineCount, 0)
        XCTAssertEqual(report.unsupportedLineCount, lines.count)
        XCTAssertEqual(report.count(.extra), 0)
        let rows = try await rows(report, filter: .unsupported)
        XCTAssertEqual(rows.map(\.lines), (1...lines.count).map { [$0] })
        XCTAssertTrue(rows.allSatisfy { $0.required == nil && $0.installed == nil && $0.reason?.isEmpty == false })
        for secret in ["private", "user", "pass", "example.invalid", "token-secret", "sha256"] {
            let filtered = try await report.page(0, filter: .all, query: secret)
            XCTAssertEqual(filtered.count, 0, secret)
        }
    }

    func testCommonVersionFormsAreExactAndMalformedFormsStayUnsupported() async throws {
        let valid = ["1", "01.002.03", "1!2.03rc4.post5.dev6+Py3-linux_x86.64", "2b1", "1.0a0", "1.0+DEV"]
        let malformed = ["1.", ".1", "1..2", "one", "1,2", "1+", "1+bad..part", "1 beta", "1!", "1rc"]
        let text = (valid + malformed).enumerated().map { "p\($0)==\($1)" }.joined(separator: "\n")
        let current = snapshot(valid.enumerated().map { ("p\($0)", $1) })
        let report = try await check(text, against: current)
        XCTAssertEqual(report.supportedLineCount, valid.count)
        XCTAssertEqual(report.unsupportedLineCount, malformed.count)
        XCTAssertEqual(report.count(.same), valid.count)
        XCTAssertEqual(report.count(.unsupported), malformed.count)
        XCTAssertEqual(report.count(.different), 0)
    }

    func testUntrustedPinNamesUnicodeAndLongComponentsRemainUnsupported() async throws {
        let invalid = ["==1", "p===2", "p==", "_bad==1", "bad.==2", "x y==1", "标记==1", "p==１", "p==1\u{FEFF}",
                       "x\u{200B}==1", "\u{FEFF}bad==1", "bad==1\u{0000}", "p==1\u{2028}other==2",
                       String(repeating: "x", count: 257) + "==1", "bad==" + String(repeating: "1", count: 257)]
        let text = (["ok==1"] + invalid).joined(separator: "\n")
        let report = try await check(text, against: snapshot([("ok", "1"), ("other", "2")]))
        XCTAssertEqual(report.supportedLineCount, 1)
        XCTAssertEqual(report.unsupportedLineCount, invalid.count)
        XCTAssertEqual(report.count(.same), 1)
        XCTAssertEqual(report.count(.extra), 1)
        let unreadable = try await rows(report, filter: .unsupported)
        XCTAssertEqual(unreadable.map(\.lines), (2...(invalid.count + 1)).map { [$0] })
    }

    func testExactPinComparisonPreservesLeadingZerosAndLocalBuildCase() async throws {
        let environment = snapshot([("a", "1.00"), ("b", "1.0+dev"), ("c", "2RC1")])
        let report = try await check("a==1.0\nb==1.0+DEV\nc==2rc1", against: environment)
        XCTAssertEqual(report.count(.different), 3)
        XCTAssertEqual(report.count(.same), 0)
    }

    func testInvalidInstalledMetadataIsAnUnsupportedRowWithoutSensitiveValues() async throws {
        let current = snapshot([("safe", "not-a-version"), ("evil\nname", "https://secret.invalid/token"),
                                ("valid", "1.0")])
        let report = try await check("safe==1.0\nvalid==1.0", against: current)
        XCTAssertEqual(report.count(.same), 1)
        XCTAssertEqual(report.count(.unsupported), 2)
        XCTAssertEqual(report.count(.different) + report.count(.missing) + report.count(.extra), 0)
        let allRows = try await rows(report)
        let rendered = allRows.map { [$0.title, $0.required, $0.installed, $0.reason].compactMap { $0 }.joined() }.joined()
        XCTAssertFalse(rendered.contains("not-a-version"))
        XCTAssertFalse(rendered.contains("secret.invalid"))
        XCTAssertFalse(rendered.contains("evil"))
    }

    func testPagingClampsAndSearchesOnlySafeFields() async throws {
        let text = (1...205).map { "Foo_Bar_\($0)==1" }.joined(separator: "\n")
        let report = try await check(text, against: snapshot([("foo-bar-2", "3"), ("extra", "1")]))
        XCTAssertEqual(report.count(.different), 1)
        XCTAssertEqual(report.count(.missing), 204)
        XCTAssertEqual(report.count(.extra), 1)
        let first = try await report.page(.min, filter: .all, query: "foo_bar")
        let middle = try await report.page(1, filter: .all, query: "FOO-BAR")
        let last = try await report.page(.max, filter: .all, query: "foo-bar")
        XCTAssertEqual(first.pages, 3)
        XCTAssertEqual(first.index, 0)
        XCTAssertEqual(last.index, 2)
        XCTAssertEqual((first.rows + middle.rows + last.rows).map(\.id), Array(1...205))
        let changed = try await report.page(99, filter: .different, query: "3")
        let extra = try await report.page(1, filter: .extra, query: "foo-bar")
        XCTAssertEqual(changed.rows.map(\.lines), [[2]])
        XCTAssertEqual(extra.count, 0)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await report.page(0, filter: .all, query: "foo-bar")
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled query returned a page")
        } catch is CancellationError {}
    }
}
