import XCTest
@testable import inchspace

@MainActor
final class PythonPackageComparisonTests: XCTestCase {
    private let environmentID = UUID()

    private func packages(_ entries: [(String, String)]) -> [PythonInstalledPackage] {
        entries.map { .init(name: $0.0, version: $0.1) }
    }

    private func comparison(_ old: [(String, String)], _ new: [(String, String)]) throws -> PythonPackageComparison {
        try XCTUnwrap(PythonPackageComparison(
            baseline: .init(environmentID: environmentID, packages: packages(old)),
            current: .init(environmentID: environmentID, packages: packages(new))
        ))
    }

    func testPEP503PreservesLeadingAndTrailingSeparators() {
        XCTAssertEqual(PythonPackageComparison.normalizedKey("My..._pkg--.Name"), "my-pkg-name")
        XCTAssertEqual(PythonPackageComparison.normalizedKey("__Foo._"), "-foo-")
        XCTAssertEqual(PythonPackageComparison.normalizedKey(".-_"), "-")
        XCTAssertNotEqual(PythonPackageComparison.normalizedKey("foo."), "foo")
    }

    func testSortedChangesKeepOriginalNamesAndExactVersionsSearchable() throws {
        let result = try comparison(
            [("zulu", "2"), ("same.Name", "3"), ("Requests_Foo", "1.00")],
            [("requests.foo", "1.0"), ("Added", "5"), ("same---NAME", "3")]
        )
        XCTAssertEqual(result.rows.map(\.key), ["added", "requests-foo", "zulu"])
        XCTAssertEqual(result.rows.map(\.kind), [.added, .versionChanged, .removed])
        XCTAssertEqual(result.count(.added), 1)
        XCTAssertEqual(result.count(.removed), 1)
        XCTAssertEqual(result.count(.versionChanged), 1)
        XCTAssertEqual(result.count(.conflict), 0)
        let change = result.rows[1]
        XCTAssertEqual(change.before.first?.name, "Requests_Foo")
        XCTAssertEqual(change.after.first?.name, "requests.foo")
        XCTAssertTrue(change.matches("REQUESTS_FOO"))
        XCTAssertTrue(change.matches("requests.foo"))
        XCTAssertTrue(change.matches("Requests-foo"))
        XCTAssertTrue(change.matches("1.00"))
        XCTAssertFalse(change.matches("zulu"))
        XCTAssertTrue(result.rows[0].matches("5"))
        XCTAssertTrue(result.rows[2].matches("zulu"))
    }

    func testConflictsRetainBothSidesAndNeverCountAsChanges() throws {
        let result = try comparison(
            [("foo", "old"), ("Bar.A", "1"), ("bar-a", "2"), ("both", "1"), ("Both", "2")],
            [("foo", "3"), ("foo", "4"), ("bar_a", "new"), ("Both", "1"), ("both", "3")]
        )
        XCTAssertEqual(result.rows.map(\.key), ["bar-a", "both", "foo"])
        XCTAssertEqual(result.count(.conflict), 3)
        XCTAssertEqual(result.count(.added) + result.count(.removed) + result.count(.versionChanged), 0)
        XCTAssertEqual(result.rows[0].before.map(\.name), ["Bar.A", "bar-a"])
        XCTAssertTrue(result.rows[0].matches("new"))
        XCTAssertEqual(result.rows[1].before.count, 2)
        XCTAssertEqual(result.rows[1].after.count, 2)
        XCTAssertEqual(result.rows[2].after.map(\.version), ["3", "4"])
        XCTAssertEqual(Set(result.rows[2].after.map(\.id)).count, 2)
        XCTAssertTrue(result.rows[2].matches("old"))
    }

    func testConflictsAgainstEmptySideAreNotAdditionsOrRemovals() throws {
        let duplicates = [("Foo", "2"), ("FOO", "1")]
        XCTAssertEqual(try comparison([], duplicates).rows.map(\.kind), [.conflict])
        XCTAssertEqual(try comparison(duplicates, []).rows.map(\.kind), [.conflict])
    }

    func testRequiresDifferentFetchesFromOneEnvironment() {
        let initial = PythonPackageSnapshot(environmentID: environmentID, packages: [])
        XCTAssertNil(PythonPackageComparison(baseline: initial, current: initial))
        XCTAssertNil(PythonPackageComparison(baseline: initial, current: .init(environmentID: UUID(), packages: [])))
        let first = PythonPackageComparisonSession(environmentID: environmentID)
        let second = PythonPackageComparisonSession(environmentID: UUID())
        let otherToken = second.beginLoad()
        let firstToken = first.beginLoad()
        XCTAssertFalse(first.accept([], token: otherToken))
        XCTAssertTrue(first.accept([], token: firstToken))
    }

    func testNoBaselineOrOnlyOneReadHasNoChangesAndClockRollbackIsValid() {
        let session = PythonPackageComparisonSession(environmentID: environmentID)
        XCTAssertFalse(session.updateBaseline())
        let old = packages([("Original", "1")])
        let token = session.beginLoad()
        XCTAssertTrue(session.accept(old, fetchedAt: .distantFuture, token: token))
        XCTAssertNil(session.comparison)
        XCTAssertEqual(session.current?.packages.map(\.name), ["Original"])
        XCTAssertTrue(session.updateBaseline())
        XCTAssertNil(session.comparison)
        XCTAssertFalse(session.canUpdateBaseline)
        let next = session.beginLoad()
        XCTAssertTrue(session.accept(old, fetchedAt: .distantPast, token: next))
        XCTAssertEqual(session.baseline?.id, token)
        XCTAssertEqual(session.current?.id, next)
        XCTAssertEqual(session.comparison?.rows.count, 0)
    }

    func testEmptyBaselineEmptyResultReplacementAndClear() {
        let session = PythonPackageComparisonSession(environmentID: environmentID)
        session.accept([], token: session.beginLoad())
        XCTAssertTrue(session.updateBaseline())
        session.accept(packages([("new", "1")]), token: session.beginLoad())
        XCTAssertEqual(session.comparison?.count(.added), 1)
        XCTAssertTrue(session.updateBaseline())
        XCTAssertNil(session.comparison)
        session.accept([], token: session.beginLoad())
        XCTAssertEqual(session.comparison?.count(.removed), 1)
        session.clearBaseline()
        XCTAssertNil(session.baseline)
        XCTAssertNil(session.comparison)
        XCTAssertEqual(session.current?.packages.count, 0)
        XCTAssertTrue(session.canUpdateBaseline)
    }

    func testCancelledTaskCannotAcceptOtherwiseValidEmptyRead() async {
        let session = PythonPackageComparisonSession(environmentID: environmentID)
        session.accept(packages([("kept", "1")]), token: session.beginLoad())
        XCTAssertTrue(session.updateBaseline())
        let token = session.beginLoad()
        let request = Task { @MainActor in session.accept([], token: token) }
        request.cancel()
        let accepted = await request.value
        XCTAssertFalse(accepted)
        XCTAssertFalse(session.loading)
        XCTAssertFalse(session.canUpdateBaseline)
        XCTAssertEqual(session.current?.packages.map(\.name), ["kept"])
        XCTAssertNil(session.comparison)
    }

    func testFailedExpiredCancelledAndDuplicateRequestsCannotRemovePackages() {
        let session = PythonPackageComparisonSession(environmentID: environmentID)
        let original = session.beginLoad()
        session.fail("无法读取", token: original)
        XCTAssertNil(session.current)
        XCTAssertFalse(session.canUpdateBaseline)
        session.accept(packages([("old", "1")]), token: session.beginLoad())
        XCTAssertTrue(session.updateBaseline())
        let stale = session.beginLoad()
        let latest = session.beginLoad()
        session.fail("过期错误", token: stale)
        XCTAssertNil(session.errorMessage)
        XCTAssertTrue(session.loading)
        XCTAssertFalse(session.accept([], token: stale))
        session.accept(packages([("old", "2")]), token: latest)
        XCTAssertFalse(session.accept([], token: latest))
        let cancelled = session.beginLoad()
        XCTAssertFalse(session.updateBaseline())
        session.invalidate()
        XCTAssertFalse(session.accept([], token: cancelled))
        let failed = session.beginLoad()
        session.fail("读取失败", token: failed)
        XCTAssertFalse(session.accept([], token: failed))
        XCTAssertFalse(session.loading)
        XCTAssertEqual(session.errorMessage, "读取失败")
        XCTAssertFalse(session.updateBaseline())
        XCTAssertEqual(session.current?.id, latest)
        XCTAssertEqual(session.baseline?.packages.first?.version, "1")
        XCTAssertEqual(session.comparison?.rows.map(\.kind), [.versionChanged])
        session.accept([], token: session.beginLoad())
        XCTAssertNil(session.errorMessage)
        XCTAssertEqual(session.comparison?.rows.map(\.kind), [.removed])
    }
}
