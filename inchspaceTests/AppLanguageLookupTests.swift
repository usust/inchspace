import XCTest
@testable import inchspace

@MainActor
final class AppLanguageLookupTests: XCTestCase {
    private let first = LanguageApplication(url: URL(fileURLWithPath: "/fixture/A/Reader.app"), name: "Reader",
                                            bundleIdentifier: "org.example.first", languages: ["en", "zh-Hans", "ja"])
    private let second = LanguageApplication(url: URL(fileURLWithPath: "/fixture/B/Reader.app"), name: "Reader",
                                             bundleIdentifier: nil, languages: ["en", "en-US", "zh-Hant", "zh_CN"])
    private let third = LanguageApplication(url: URL(fileURLWithPath: "/fixture/Notes.app"), name: "Notes",
                                            bundleIdentifier: "com.apple.lookup-fixture", languages: ["en", "ja"])
    private let undeclared = LanguageApplication(url: URL(fileURLWithPath: "/fixture/Empty.app"), name: "Empty",
                                                 bundleIdentifier: nil, languages: [])

    private func fixture() -> AppLanguageViewModel {
        let model = AppLanguageViewModel()
        model.applications = [first, second, third, undeclared]
        return model
    }

    func testRawCodesAndLocalizedNamesFindDistinctDeclarationsByPath() throws {
        let model = fixture()
        model.search = "reader"
        model.openLanguageLookup()
        let lookup = try XCTUnwrap(model.languageLookup)
        XCTAssertEqual(lookup.scopeTitle, "当前筛选的 2 个应用")
        XCTAssertEqual(lookup.applications.map(\.id), [first.id, second.id])
        let counts = Dictionary(uniqueKeysWithValues: lookup.languages.map { ($0.id, $0.count) })
        XCTAssertEqual(counts, ["en": 2, "en-US": 1, "zh-Hans": 1, "zh-Hant": 1, "zh_CN": 1, "ja": 1])
        XCTAssertEqual(lookup.matches("  ZH-hAnS\n").map(\.id), ["zh-Hans"])
        XCTAssertEqual(lookup.matches(LanguageApplication.languageName("ja")).map(\.id), ["ja"])
        XCTAssertTrue(lookup.matches("missing-language").isEmpty)
        XCTAssertEqual(lookup.matches(" ").map(\.id), lookup.languages.map(\.id))
        XCTAssertFalse(model.selectDeclaringApps("zh", in: lookup.id))
        XCTAssertTrue(model.selections.isEmpty)
        XCTAssertTrue(model.selectDeclaringApps("zh_CN", in: lookup.id))
        XCTAssertEqual(model.selections, [second.id])
        XCTAssertNil(model.languageLookup)
        XCTAssertEqual(model.search, "reader")
        XCTAssertEqual(model.filter, .all)
        XCTAssertFalse(model.isScanning)
    }

    func testSelectedScopeNeverExpandsAndPartialOrCompleteStaleSelectionIsRejected() throws {
        let model = fixture()
        model.selections = [second.id, third.id]
        model.openLanguageLookup()
        let lookup = try XCTUnwrap(model.languageLookup)
        XCTAssertEqual(lookup.scopeTitle, "已选的 2 个应用")
        XCTAssertEqual(lookup.applications, [second, third])
        XCTAssertTrue(model.selectDeclaringApps("ja", in: lookup.id))
        XCTAssertEqual(model.selection, third.id)

        model.search = "reader"
        for stale in [Set([first.id, third.id]), [third.id], [first.id, "/fixture/missing.app"]] {
            model.selections = stale
            model.openLanguageLookup()
            XCTAssertNil(model.languageLookup)
            XCTAssertEqual(model.selections, stale)
        }
        model.search = "nothing"
        model.openLanguageLookup()
        XCTAssertNil(model.languageLookup)
    }

    func testOnlyApplicationsDeclaringTheExactCodeAreSelectedAcrossSourceAndSearch() throws {
        let model = fixture()
        model.filter = .user
        model.search = "reader"
        model.openLanguageLookup()
        let lookup = try XCTUnwrap(model.languageLookup)
        XCTAssertTrue(model.selectDeclaringApps("en", in: lookup.id))
        XCTAssertEqual(model.selections, [first.id, second.id])
        XCTAssertEqual(model.filter, .user)
        XCTAssertEqual(model.search, "reader")
        XCTAssertNil(model.batch.result)
        XCTAssertNil(model.error)
    }

    func testEmptyDeclarationsCannotSelectOrEraseAnExistingSelection() throws {
        let model = fixture()
        model.selection = undeclared.id
        model.openLanguageLookup()
        let lookup = try XCTUnwrap(model.languageLookup)
        XCTAssertTrue(lookup.languages.isEmpty)
        XCTAssertEqual(lookup.applications, [undeclared])
        XCTAssertFalse(model.selectDeclaringApps("", in: lookup.id))
        model.closeLanguageLookup(lookup.id)
        XCTAssertEqual(model.selection, undeclared.id)
    }

    func testOriginalSearchSourceSelectionAndAllVisibleMetadataAreRecheckedBeforeReturning() throws {
        let mutations: [(AppLanguageViewModel) -> Void] = [
            { $0.search = "READER" },
            { $0.filter = .user },
            { $0.selections.removeAll() },
            { $0.applications.removeLast(3) },
            { $0.applications.append(LanguageApplication(url: URL(fileURLWithPath: "/fixture/C/Reader.app"), name: "Reader",
                                                          bundleIdentifier: nil, languages: [])) },
            { [second] in $0.applications[1] = LanguageApplication(url: second.url, name: second.name,
                                                                   bundleIdentifier: "new.identifier", languages: second.languages) },
            { [second] in $0.applications[1] = LanguageApplication(url: second.url, name: second.name,
                                                                   bundleIdentifier: second.bundleIdentifier, languages: ["fr"]) },
            { [second] in $0.applications[1] = LanguageApplication(url: URL(fileURLWithPath: "/fixture/Z/Reader.app"),
                                                                   name: second.name, bundleIdentifier: nil, languages: second.languages) }
        ]
        for (index, mutate) in mutations.enumerated() {
            let model = fixture()
            model.search = "reader"
            model.selections = [first.id, second.id]
            model.openLanguageLookup()
            let lookup = try XCTUnwrap(model.languageLookup)
            mutate(model)
            let original = model.selections
            XCTAssertFalse(lookup.isCurrent(in: model), "mutation \(index)")
            XCTAssertFalse(model.selectDeclaringApps("ja", in: lookup.id), "mutation \(index)")
            XCTAssertEqual(model.selections, original)
        }
    }

    func testOldCloseAndConfirmCannotConsumeAReopenedLookup() throws {
        let model = fixture()
        model.openLanguageLookup()
        let old = try XCTUnwrap(model.languageLookup)
        model.openLanguageLookup()
        XCTAssertEqual(model.languageLookup?.id, old.id)
        model.closeLanguageLookup(old.id)
        model.openLanguageLookup()
        let current = try XCTUnwrap(model.languageLookup)
        model.closeLanguageLookup(old.id)
        XCTAssertFalse(model.selectDeclaringApps("en", in: old.id))
        XCTAssertEqual(model.languageLookup?.id, current.id)
        XCTAssertTrue(model.selections.isEmpty)
        XCTAssertTrue(model.selectDeclaringApps("ja", in: current.id))
        XCTAssertFalse(model.selectDeclaringApps("en", in: current.id))
        XCTAssertEqual(model.selections, [first.id, third.id])
    }

    func testEmptyAndNonemptyDraftsRemainUntouchedWhenSelectingOrCancelling() throws {
        let model = fixture()
        model.preferenceReadable = true
        model.savedLanguage = "en"
        model.selection = first.id
        model.chooseDraft("")
        model.selection = third.id
        model.chooseDraft("ja")
        model.selections.removeAll()
        let expected = [first.id: "", third.id: "ja"]
        XCTAssertEqual(model.drafts, expected)
        model.openLanguageLookup()
        let cancelled = try XCTUnwrap(model.languageLookup)
        model.closeLanguageLookup(cancelled.id)
        XCTAssertEqual(model.drafts, expected)
        model.openLanguageLookup()
        let lookup = try XCTUnwrap(model.languageLookup)
        XCTAssertTrue(model.selectDeclaringApps("zh-Hans", in: lookup.id))
        XCTAssertEqual(model.selection, first.id)
        XCTAssertEqual(model.drafts, expected)
        XCTAssertEqual(model.savedLanguage, "en")
        XCTAssertEqual(model.selectedLanguage, "ja")
    }

    func testScanSaveRestartAndRunningBatchBlockBothOpeningAndReturning() throws {
        for busy in [\AppLanguageViewModel.isScanning, \.isSaving, \.isRestarting] {
            let model = fixture()
            model[keyPath: busy] = true
            model.openLanguageLookup()
            XCTAssertNil(model.languageLookup)
            model[keyPath: busy] = false
            model.openLanguageLookup()
            let lookup = try XCTUnwrap(model.languageLookup)
            model[keyPath: busy] = true
            XCTAssertFalse(model.selectDeclaringApps("en", in: lookup.id))
            XCTAssertTrue(model.selections.isEmpty)
        }
        let model = fixture()
        model.openLanguageLookup()
        let lookup = try XCTUnwrap(model.languageLookup)
        model.batch.run(ids: [first.id], title: "模拟批处理", operation: { _ in })
        XCTAssertFalse(model.selectDeclaringApps("en", in: lookup.id))
        model.closeLanguageLookup(lookup.id)
        model.openLanguageLookup()
        XCTAssertNil(model.languageLookup)
        model.batch.cancel()
    }
}
