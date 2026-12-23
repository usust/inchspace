import XCTest
@testable import inchspace

@MainActor
final class HostsMappingReviewTests: XCTestCase {
    private let parser = HostsParser()

    func testAliasesDuplicateAndMultipleGroupsOverlapAndPreserveOriginalLines() async throws {
        let source = """
        # heading
        127.0.0.1 localhost Example.test EXAMPLE.test # original
        ::1 localhost
        127.0.0.1 EXAMPLE.test demo.test
        # inchspace:disabled 127.0.0.2 demo.test
        192.0.2.7 example.TEST demo.test
        192.0.2.8 example.test
        invalid demo.test
        """
        let document = parser.parse(source)
        let result = try await HostsMappingReview.analyze(document)
        XCTAssertEqual(result.lines.map(\.number), [2, 3, 4, 6, 7])
        XCTAssertTrue(result.lines[0].isSystem)
        XCTAssertFalse(result.lines[2].isSystem)
        XCTAssertEqual(result.lines[0].raw, "127.0.0.1 localhost Example.test EXAMPLE.test # original")
        XCTAssertEqual(result.groups.map(\.hostname), ["Example.test", "demo.test"])
        XCTAssertEqual(result.groups[0].matches.map(\.lineIndex), [0, 2, 3, 4])
        XCTAssertEqual(result.groups[0].matches.map(\.count), [2, 1, 1, 1])
        XCTAssertEqual(result.groups[0].matches.map(\.alias), ["Example.test", "EXAMPLE.test", "example.TEST", "example.test"])
        XCTAssertEqual(result.groups[0].addressCount, 3)
        XCTAssertEqual(result.groups[0].duplicateCount, 2)
        XCTAssertEqual(result.duplicates, 2)
        XCTAssertEqual(result.multiple, 2)
        XCTAssertEqual(document.rendered, source)
    }

    func testIPv6NormalizationAndFamilySeparation() async throws {
        let document = parser.parse("""
        2001:db8::1 api.test
        2001:0DB8:0:0:0:0:0:1 API.TEST
        192.0.2.44 api.test
        127.0.0.1 localhost
        ::1 localhost
        """)
        let result = try await HostsMappingReview.analyze(document)
        XCTAssertEqual(result.groups.count, 1)
        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.family, .ipv6)
        XCTAssertEqual(group.matches.map(\.lineIndex), [0, 1])
        XCTAssertEqual(group.addressCount, 1)
        XCTAssertEqual(result.duplicates, 1)
        XCTAssertEqual(result.multiple, 0)
    }

    func testInterfaceScopesRemainDistinctWithoutLookingUpInterfaces() async throws {
        var document = parser.parse(String(repeating: "fe80::1 scoped.test\n", count: 4))
        for (index, address) in ["fe80::1%zoneA", "fe80:0:0:0:0:0:0:1%zoneA", "fe80::1%zoneB", "fe80::1"].enumerated() {
            document.lines[index].entry?.address = address
            document.lines[index].raw = address + " scoped.test"
        }
        let result = try await HostsMappingReview.analyze(document)
        XCTAssertEqual(result.groups.first?.addressCount, 3)
        XCTAssertEqual(result.duplicates, 1)
        XCTAssertEqual(result.multiple, 1)
    }

    func testFilteringByGroupNameAndOriginalAddressAlwaysKeepsEverySourceLine() async throws {
        let result = try await HostsMappingReview.analyze(parser.parse("""
        192.0.2.3 active.test other.test # private note
        192.0.2.4 active.test
        192.0.2.3 OTHER.TEST
        192.0.2.3 active.test
        """))
        let address = try await result.matching(.all, search: " 2.4 ")
        XCTAssertEqual(address.map(\.hostname), ["active.test"])
        XCTAssertEqual(address.first?.matches.map(\.lineIndex), [0, 1, 3])
        let duplicate = try await result.matching(.duplicate, search: "TEST")
        let multiple = try await result.matching(.multiple, search: "")
        XCTAssertEqual(duplicate.map(\.hostname), ["active.test", "other.test"])
        XCTAssertEqual(multiple.map(\.hostname), ["active.test"])
        let comment = try await result.matching(.all, search: "private")
        XCTAssertTrue(comment.isEmpty)
    }

    func testEmptyAndDisabledSourcesAreDistinctFromCleanEnabledRows() async throws {
        for source in ["", "# comment", "# inchspace:disabled 127.0.0.1 inactive inactive", "not a mapping"] {
            let result = try await HostsMappingReview.analyze(parser.parse(source))
            XCTAssertTrue(result.lines.isEmpty)
            XCTAssertTrue(result.groups.isEmpty)
        }
        let clean = try await HostsMappingReview.analyze(parser.parse("127.0.0.1 localhost\n::1 localhost"))
        XCTAssertEqual(clean.lines.count, 2)
        XCTAssertTrue(clean.groups.isEmpty)
    }

    func testOccurrenceLimitCountsAliasesAndDoesNotIncludeDisabledMappings() async throws {
        let count = HostsMappingReview.limit
        let source = "# inchspace:disabled 192.0.2.2 skip.test\n192.0.2.4 " + String(repeating: "a ", count: count)
        var document = parser.parse(source)
        let exact = try await HostsMappingReview.analyze(document)
        XCTAssertEqual(exact.duplicates, count - 1)
        XCTAssertEqual(exact.groups.first?.matches.map(\.lineIndex), [0])
        XCTAssertEqual(exact.groups.first?.matches.first?.count, count)
        document.lines[0].entry?.enabled = true
        do {
            _ = try await HostsMappingReview.analyze(document)
            XCTFail("An oversized review must not return partial counts")
        } catch HostsMappingReview.ReviewError.oversized { }
    }

    func testLongLineSegmentsRetainEveryUnicodeScalarAndRawAlias() async throws {
        let raw = "192.0.2.22 a.test A.test " + String(repeating: "é😀e\u{301}.test ", count: 984)
        let result = try await HostsMappingReview.analyze(parser.parse(raw))
        let line = try XCTUnwrap(result.lines.first)
        let chunks = try await line.segments()
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.unicodeScalars.count <= 256 })
        XCTAssertTrue(chunks.joined().utf8.elementsEqual(raw.utf8))
    }

    func testCancellationDoesNotReturnAnalysisOrSearchResults() async throws {
        let document = parser.parse("192.0.2.1 a.test a.test")
        let analysis = Task { @MainActor in try await HostsMappingReview.analyze(document) }
        analysis.cancel()
        do { _ = try await analysis.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
        let review = try await HostsMappingReview.analyze(document)
        let search = Task { @MainActor in try await review.matching(.all, search: "a") }
        search.cancel()
        do { _ = try await search.value; XCTFail("Expected cancellation") }
        catch is CancellationError { }
    }

    func testLoadFailureInvalidatesPreviousReviewEvenAfterErrorDismissal() async throws {
        let model = HostsViewModel { _, _ in XCTFail("Review must not write") }
        XCTAssertFalse(model.hasLoaded)
        XCTAssertNil(model.reviewRevision)
        model.load { parser.parse("192.0.2.4 api.test api.test") }
        let previous = try XCTUnwrap(model.reviewRevision)
        XCTAssertTrue(model.hasLoaded)
        model.load { throw HostsError.invalidContent }
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(model.document.entries.count, 1)
        model.presentedError = nil
        XCTAssertNil(model.reviewRevision)
        model.load { parser.parse("") }
        XCTAssertNotEqual(try XCTUnwrap(model.reviewRevision), previous)
        XCTAssertTrue(model.document.entries.isEmpty)
    }

    func testFailedWriteInvalidatesReviewAndSuccessfulWriteCreatesAFreshRevision() async throws {
        for fail in [true, false] {
            let model = HostsViewModel { _, _ in if fail { throw HostsError.changedOnDisk } }
            model.load { parser.parse("192.0.2.2 sample.test") }
            let revision = try XCTUnwrap(model.reviewRevision)
            let entry = try XCTUnwrap(model.document.entries.first)
            _ = try await model.batchChange(.disable, ids: [entry.id])
            XCTAssertNotEqual(model.reviewRevision, revision)
            XCTAssertEqual(model.reviewRevision == nil, fail)
        }
    }
}
