import Foundation
import XCTest
@testable import inchspace

nonisolated final class ToolboxURLParameterAuditTests: XCTestCase {
    private typealias Audit = ToolboxURLParameterAudit
    private let base = "https://example.invalid/"

    private func reject(_ a: String, _ b: String? = nil, expected: Audit.Failure,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Audit.compare(a, b)
            XCTFail("Unexpected partial results", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? Audit.Failure, expected, file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("private"), file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("example.invalid"), file: file, line: line)
        }
    }

    func testNoQueryBareQuestionAndExcludedFragmentRemainDistinct() async throws {
        let empty = try await Audit.compare(base + "#private?not=a&b=%", base + "?#private?x=1")
        XCTAssertEqual(empty.a, .init(query: .absent, hasFragment: true, count: 0))
        XCTAssertEqual(empty.b, .init(query: .explicitEmpty, hasFragment: true, count: 0))
        XCTAssertTrue(empty.rows.isEmpty)
        let parsed = try await Audit.compare(base + "?a=b?c%23d#ignored %GG\t\u{0}\u{202E}?private&b=2", base + "?")
        XCTAssertEqual(parsed.a, .init(query: .items, hasFragment: true, count: 1))
        XCTAssertEqual(parsed.b, .init(query: .explicitEmpty, hasFragment: false, count: 0))
        XCTAssertEqual(parsed.rows.first?.a?.value, "b?c#d")
        XCTAssertEqual(parsed.rows.first?.status, .onlyA)
        let other = try await Audit.compare(base, base + "?a&b#")
        XCTAssertEqual(other.rows.map(\.status), [.onlyB, .onlyB])
        XCTAssertEqual(other.b?.hasFragment, true)
    }

    func testEachSideRequiresOneLineEvenAfterAFragment() async throws {
        for separator in ["\r", "\n", "\r\n", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}"] {
            await reject(base + "?x=1#private" + separator + base + "?y=2", expected: .multipleLines(.a))
            await reject(base, base + "#" + separator, expected: .multipleLines(.b))
            await reject(base + "?x&y=" + separator + "#private", expected: .invalidItem(.a, 2))
            await reject(base + separator + "#private", expected: .invalidURL(.a))
        }
        await reject(base + "?x&y=%GG#private\n", expected: .invalidEscape(.a, 2))
        let report = try await Audit.compare(base + "?x=%0A# %GG %0A")
        XCTAssertEqual(report.rows.first?.a?.value, "\n")
        XCTAssertTrue(report.a.hasFragment)
    }

    func testSingleAddressRetainsMissingEqualsEmptyKeysAndDecodedDelimiters() async throws {
        let report = try await Audit.compare(base + "?flag&flag=&=1&=&a%26b%3Dc=x=y;z%26%3D&标签[]=中文")
        XCTAssertNil(report.b)
        XCTAssertFalse(report.form)
        XCTAssertEqual(report.a.count, 6)
        XCTAssertEqual(report.rows.map(\.key), ["flag", "flag", "", "", "a&b=c", "标签[]"])
        XCTAssertEqual(report.rows.map(\.occurrence), [1, 2, 1, 2, 1, 1])
        XCTAssertEqual(report.rows.map { $0.a?.position }, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(report.rows.map { $0.a?.value }, [nil, "", "1", "", "x=y;z&=", "中文"])
        XCTAssertTrue(report.rows.allSatisfy { $0.status == .single && !$0.moved && $0.b == nil })
        let pair = try await Audit.compare(base + "?flag&flag=", base + "?flag=&flag")
        XCTAssertEqual(pair.rows.map(\.status), [.different, .different])
    }

    func testPairByDecodedKeyAndOccurrenceKeepsPositionsAndAppendsOnlyRightExtras() async throws {
        let left = base + "?k=1&x=2&%6b=3&a=4&k=5&k=6"
        let right = base + "?b=1&k=1&%6B=9&k=5&x=2&c&b=3"
        let report = try await Audit.compare(left, right)
        XCTAssertEqual(report.rows.map(\.id), Array(1...9))
        XCTAssertEqual(report.rows.map(\.key), ["k", "x", "k", "a", "k", "k", "b", "c", "b"])
        XCTAssertEqual(report.rows.map(\.occurrence), [1, 1, 2, 1, 3, 4, 1, 1, 2])
        XCTAssertEqual(report.rows.map { $0.a?.position }, [1, 2, 3, 4, 5, 6, nil, nil, nil])
        XCTAssertEqual(report.rows.map { $0.b?.position }, [2, 5, 3, nil, 4, nil, 1, 6, 7])
        XCTAssertEqual(report.rows.map(\.moved), [true, true, false, false, true, false, false, false, false])
        XCTAssertEqual(report.rows.map(\.status), [.same, .same, .different, .onlyA, .same, .onlyA, .onlyB, .onlyB, .onlyB])
        let again = try await Audit.compare(left, right)
        XCTAssertNotEqual(report.id, again.id)
    }

    func testPlusModeAppliesToBothNamesAndValuesExactlyOnce() async throws {
        let a = base + "?a+b=+%2B%20&%2b=%252B&%2520=%2526%253D"
        let b = base + "?a%20b=%20%2b+&+=%252B&%2520=%2526%253D"
        let literal = try await Audit.compare(a, b)
        XCTAssertFalse(literal.form)
        XCTAssertEqual(literal.rows.map(\.key), ["a+b", "+", "%20", "a b"])
        XCTAssertEqual(literal.rows.map { $0.a?.value }, ["++ ", "%2B", "%26%3D", nil])
        XCTAssertEqual(literal.rows.map(\.status), [.onlyA, .same, .same, .onlyB])
        let form = try await Audit.compare(a, b, form: true)
        XCTAssertTrue(form.form)
        XCTAssertEqual(form.rows.map(\.key), ["a b", "+", "%20", " "])
        XCTAssertEqual(form.rows.first?.a?.value, " + ")
        XCTAssertEqual(form.rows.map(\.status), [.same, .onlyA, .same, .onlyB])
    }

    func testByteIdentityPreservesBOMCaseAndCanonicallyEquivalentUnicode() async throws {
        let a = base + "?é=é&e%CC%81=second&Key=&%EF%BB%BFk=%ef%bb%bfv&x=%00"
        let b = base + "?e\u{301}=second&%C3%A9=e%CC%81&key=&k=v&x=%00"
        let report = try await Audit.compare(a, b)
        XCTAssertEqual(report.rows.map(\.status), [.different, .same, .onlyA, .onlyA, .same, .onlyB, .onlyB])
        XCTAssertEqual(report.rows.map(\.occurrence), Array(repeating: 1, count: 7))
        XCTAssertEqual(report.rows.map { $0.b?.position }, [2, 1, nil, nil, 5, 3, 4])
        XCTAssertEqual(Array(report.rows[0].key.utf8), [0xC3, 0xA9])
        XCTAssertEqual(Array(report.rows[1].key.utf8), [0x65, 0xCC, 0x81])
        XCTAssertEqual(Array(report.rows[3].key.utf8), [0xEF, 0xBB, 0xBF, 0x6B])
        XCTAssertEqual(Array(try XCTUnwrap(report.rows[3].a?.value).utf8), [0xEF, 0xBB, 0xBF, 0x76])
        XCTAssertEqual(report.rows[4].a?.value, "\u{0}")
    }

    func testDisplayEscapesControlsBidiWhitespaceInvisibleMarksAndLiteralBackslashes() async throws {
        let report = try await Audit.compare(base + "?a%0A%09%0D%5C=%E2%80%AE%00%20%E2%80%8B%EF%BB%BF")
        let row = try XCTUnwrap(report.rows.first)
        XCTAssertEqual(Audit.display(row.key), #"a\u{A}\u{9}\u{D}\\"#)
        XCTAssertEqual(Audit.display(try XCTUnwrap(row.a?.value)), #"\u{202E}\u{0}\u{20}\u{200B}\u{FEFF}"#)
        XCTAssertEqual(Audit.display("e\u{301}\u{2028}\u{00AD}\u{FE0F}"), #"e\u{301}\u{2028}\u{AD}\u{FE0F}"#)
        XCTAssertNotEqual(Audit.display("\n"), Audit.display(#"\u{A}"#))
        XCTAssertEqual(Audit.display("中文[]+"), "中文[]+")
    }

    func testReportedDataExcludesSchemeHostPathAndFragment() async throws {
        let report = try await Audit.compare("HTTP://private.invalid/private?one=value#private", "https://example.invalid/?one=value")
        let description = String(reflecting: report)
        XCTAssertFalse(description.contains("private"))
        XCTAssertFalse(description.contains("example.invalid"))
        XCTAssertEqual(report.rows.map(\.status), [.same])
        XCTAssertTrue(report.a.hasFragment)
    }

    func testOnlyHTTPWithHostsNoIdentityAndValidPort() async throws {
        for address in ["HTTPS://例子.测试/路径?x=值", "http://localhost:1", "https://[::1]:65535/p%20x?x[]=1",
                        "https://127.0.0.1:80/", "https://example.invalid./%23?中文=中文"] {
            _ = try await Audit.compare(address)
        }
        for invalid in ["", "example.invalid", "/relative", "ftp://example.invalid", "file:///tmp/private", "https:///x",
                        "https://", "http://:80", "https://[bad]", "https://example..invalid", "http://x%40private.invalid",
                        "https://abc\\def", "https://private.invalid/a b", "https://private.invalid/%", base + "%ZZ",
                        base + "%FF", "\n" + base, base + "\u{0}", base + "\t", base + "\u{00a0}"] {
            await reject(invalid, expected: .invalidURL(.a))
        }
        for user in ["private", "private:password", ":private", "", "private%40x"] {
            await reject(base, "https://\(user)@example.invalid", expected: .credentials(.b))
        }
        for port in ["", "0", "-1", "+90", "65536", "9999999999999999999999999", "private"] {
            await reject("https://example.invalid:\(port)?private", expected: .invalidPort(.a))
        }
    }

    func testEmptySegmentsLiteralControlsAndInvalidEscapesFailTheWholeSide() async {
        await reject(base + "?&a=1", expected: .emptyItem(.a, 1))
        await reject(base, base + "?a=1&&private", expected: .emptyItem(.b, 2))
        await reject(base + "?a=1&b=2&", expected: .emptyItem(.a, 3))
        for malformed in ["%", "%0", "%ZZ", "%2z", "private=%GG", "private=50%"] {
            await reject(base + "?valid=1", base + "?ok&private&" + malformed, expected: .invalidEscape(.b, 3))
        }
        for malformed in ["%FF", "%C0%AF", "private=%ED%A0%80", "private=%F4%90%80%80", "%E2%82", "%80"] {
            await reject(base + "?ok&" + malformed, expected: .invalidUTF8(.a, 2))
        }
        for invalid in [" ", "\r", "\n", "\t", "\u{202e}", "\u{0}", "\u{A0}", "<", "\\"] {
            await reject(base + "?x&private=" + invalid, expected: .invalidItem(.a, 2))
        }
    }

    func testPerSideLimitsCountOriginalUTF8BytesAndAllOccurrences() async throws {
        let prefix = base + "?x=中#"
        let exact = prefix + String(repeating: "a", count: 32_768 - prefix.utf8.count)
        _ = try await Audit.compare(exact, exact)
        await reject(exact + "x", expected: .tooLarge(.a))
        await reject(base, exact + "x", expected: .tooLarge(.b))
        let a = base + "?" + Array(repeating: "a", count: 200).joined(separator: "&")
        let b = base + "?" + Array(repeating: "b", count: 200).joined(separator: "&")
        let report = try await Audit.compare(a, b)
        XCTAssertEqual(report.rows.count, 400)
        XCTAssertEqual(report.rows.last?.occurrence, 200)
        await reject(a + "&a", expected: .tooManyItems(.a))
        await reject(a, b + "&b", expected: .tooManyItems(.b))
    }

    func testCancellationPrecedesValidationAndNoPartialResultIsPublished() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Audit.compare("")
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled audit returned results")
        } catch is CancellationError {}
    }
}
