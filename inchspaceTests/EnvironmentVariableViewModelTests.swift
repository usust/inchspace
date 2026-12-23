import Foundation
import XCTest
@testable import inchspace

@MainActor
final class EnvironmentVariableViewModelTests: XCTestCase {
    private func makeModel(_ service: EnvironmentVariableService, defaults: UserDefaults? = nil) -> EnvironmentVariableViewModel {
        let suite = "EnvironmentVariableViewModelTests.\(UUID())"
        let isolated = defaults ?? UserDefaults(suiteName: suite)!
        if defaults == nil {
            addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        }
        let terminal = TerminalTestSupport.makeManager(preferences: TerminalPreferences(defaults: isolated), testCase: self)
        return EnvironmentVariableViewModel(service: service, terminalManager: terminal, defaults: isolated)
    }

    func testSameFileDuplicatesCannotDeleteAFilteredOutSource() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "env-delete-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appending(path: ".zprofile"), rc = home.appending(path: ".zshrc")
        try "export SHARED=1\nexport SHARED=2\n".write(to: profile, atomically: true, encoding: .utf8)
        try "export SHARED=3\n".write(to: rc, atomically: true, encoding: .utf8)
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: [:], updatesEnvironmentStore: false)
        let model = makeModel(service)
        model.load()
        let row = try XCTUnwrap(model.filteredVariables.first)
        XCTAssertEqual(model.deletionFiles(for: row), [profile, rc])
        model.sourceFilter = .file(profile)
        XCTAssertEqual(model.deletionFiles(for: row), [profile])
        model.delete(row, sources: [profile, rc])
        XCTAssertNotNil(model.presentedError)
        XCTAssertTrue(try String(contentsOf: profile, encoding: .utf8).contains("SHARED"))
        model.delete(row, sources: [profile])
        XCTAssertFalse(try String(contentsOf: profile, encoding: .utf8).contains("SHARED"))
        XCTAssertEqual(try String(contentsOf: rc, encoding: .utf8), "export SHARED=3\n")
        let directory = home.appending(path: ".profile")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        XCTAssertNil(service.reloadCommand(for: directory))
    }

    func testResumingDraftRequiresReviewAfterAnExternalWriteAndReload() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "env-resume-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: ".zprofile")
        try "export SHARED=initial\n".write(to: file, atomically: true, encoding: .utf8)
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: [:], updatesEnvironmentStore: false)
        let model = makeModel(service)
        model.load()
        let source = try XCTUnwrap(model.filteredVariables.first?.sources.first)
        model.updateDraft(.init(value: "draft", exportToPath: false), name: "SHARED", source: source)
        try "export SHARED=external\n".write(to: file, atomically: true, encoding: .utf8)
        model.reload()
        let fresh = try XCTUnwrap(model.filteredVariables.first)
        model.edit(fresh, source: try XCTUnwrap(fresh.sources.first))
        let preview = model.writePreview(name: "SHARED", destination: file)
        XCTAssertTrue(model.draftNeedsReview(name: "SHARED", preview: preview))
        model.save(name: "SHARED", value: "draft", destination: file, exportToPath: false)
        XCTAssertTrue(model.showsEditor)
        XCTAssertEqual(service.getEnvironmentVariable("SHARED")?.effectiveValue, "external")
        model.save(name: "SHARED", value: "draft", destination: file, exportToPath: false, reviewed: preview)
        XCTAssertFalse(model.showsEditor)
        XCTAssertTrue(model.drafts.isEmpty)
        XCTAssertEqual(service.getEnvironmentVariable("SHARED")?.effectiveValue, "draft")
    }

    func testPreviewFollowsEffectiveFileAndRefusesStaleOverwriteAndAmbiguousReload() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "preview-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appending(path: ".zprofile"), rc = home.appending(path: ".zshrc")
        try "export A=1\nexport A=2\n".write(to: profile, atomically: true, encoding: .utf8)
        try "export A=3\n".write(to: rc, atomically: true, encoding: .utf8)
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: [:], updatesEnvironmentStore: false)
        let model = makeModel(service)
        model.load()
        XCTAssertEqual(model.writePreview(name: "A", destination: nil).target, rc)
        XCTAssertEqual(model.writePreview(name: "B", destination: nil).target, profile)
        let preview = model.writePreview(name: "A", destination: profile)
        XCTAssertEqual(preview.replacedCount, 2)
        XCTAssertTrue(preview.willBeOverridden)
        XCTAssertEqual(model.reloadFiles(for: model.filteredVariables), [profile, rc])
        XCTAssertEqual(service.reloadCommand(for: rc), "source ~/.zshrc")
        XCTAssertNil(service.reloadCommand(for: home.appending(path: "other")))
        try "export A=4\n".write(to: rc, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try service.updateEnvironmentVariable(name: "A", value: "5", destination: profile, expected: preview))
        XCTAssertEqual(try String(contentsOf: profile, encoding: .utf8), "export A=1\nexport A=2\n")
    }

    func testExpandedReferencesAndLiteralCopiesKeepSensitiveValuesMasked() async throws {
        let suite = "environment-references-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appending(path: ".zprofile")
        try """
            export API_TOKEN='demo-value'
            LOCAL="$API_TOKEN"
            export AUTH_INFO="prefix=${LOCAL}"
            export LITERAL='$API_TOKEN'
            export CUSTOM='manual'
            export LABEL="$CUSTOM"
            """.write(to: profile, atomically: true, encoding: .utf8)
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: [:], updatesEnvironmentStore: false)
        let model = makeModel(service, defaults: defaults)
        model.load()
        XCTAssertTrue(model.isPrivate("AUTH_INFO"))
        XCTAssertFalse(model.isPrivate("LITERAL"))
        model.searchText = "demo-value"
        XCTAssertTrue(model.filteredVariables.isEmpty)
        XCTAssertFalse(model.isPrivate("LABEL"))
        model.togglePrivate("CUSTOM")
        XCTAssertTrue(model.isPrivate("LABEL"))
        model.togglePrivate("CUSTOM")
        XCTAssertFalse(model.isPrivate("LABEL"))
        let source = try XCTUnwrap(model.variables.first { $0.name == "AUTH_INFO" })
        XCTAssertFalse(source.sources.contains { $0.id.contains("demo-value") })
        _ = try await model.duplicate(model.copyDefinitions(for: [source]), names: ["AUTH_INFO": "AUTH_INFO_COPY"])
        model.load()
        XCTAssertTrue(model.isPrivate("AUTH_INFO_COPY"))
        XCTAssertTrue(model.filteredVariables.isEmpty)
    }

    func testMaskedValuesAreNotSearchableAndOnlyManualNamesPersist() throws {
        let suite = "environment-private-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try "export API_TOKEN='demo-value'\nexport SHARED='ordinary'\n".write(
            to: home.appending(path: ".zprofile"), atomically: true, encoding: .utf8
        )
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: [:], updatesEnvironmentStore: false)
        let model = makeModel(service, defaults: defaults)
        model.load()
        for name in ["API_TOKEN", "Secret", "db_password", "cloud_API_KEY", "AccessKey"] {
            XCTAssertTrue(model.isPrivate(name))
            XCTAssertEqual(model.presentationValue(name: name, value: "demo-value"), "••••••••")
            XCTAssertEqual(model.presentationValue(name: name, value: "demo-value", revealed: true), "demo-value")
        }
        model.searchText = "demo-value"
        XCTAssertTrue(model.filteredVariables.isEmpty)
        model.searchText = "token"
        XCTAssertEqual(model.export(model.filteredVariables, shell: true), "export API_TOKEN='demo-value'")
        model.searchText = "ordinary"
        XCTAssertEqual(model.filteredVariables.map(\.name), ["SHARED"])
        model.togglePrivate("SHARED")
        XCTAssertTrue(model.filteredVariables.isEmpty)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)?["environment.privateNames"] as? [String], ["SHARED"])
        let reopened = makeModel(service, defaults: defaults)
        XCTAssertTrue(reopened.isPrivate("SHARED"))
        reopened.togglePrivate("SHARED")
        XCTAssertFalse(reopened.isPrivate("SHARED"))
    }

    func testDraftSurvivesFilterAndReloadAndIsDiscardedPerFile() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "environment-draft-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        for file in [".zprofile", ".zshrc"] {
            try "export SHARED='initial'\n".write(to: home.appending(path: file), atomically: true, encoding: .utf8)
        }
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: [:], updatesEnvironmentStore: false)
        let model = makeModel(service)
        model.load()
        let item = try XCTUnwrap(model.filteredVariables.first)
        let sources = model.editableSources(for: item)
        XCTAssertEqual(sources.count, 2)
        for source in sources {
            model.updateDraft(.init(value: source.displayName, exportToPath: false), name: item.name, source: source)
        }
        model.searchText = "no-match"
        model.load()
        XCTAssertEqual(model.drafts.count, 2)
        let first = try XCTUnwrap(sources.first)
        model.discardDrafts(named: item.name, in: [try XCTUnwrap(first.fileURL)])
        XCTAssertEqual(model.drafts.count, 1)
        let last = try XCTUnwrap(sources.last)
        XCTAssertEqual(model.drafts.first?.value.value, last.displayName)
        model.updateDraft(.init(value: last.value, exportToPath: last.isExportedToPath), name: item.name, source: last)
        XCTAssertTrue(model.drafts.isEmpty)
    }

    func testDuplicateRespectsSourceFilterAndReportsProcessOnlyWithoutItsValue() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "environment-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appending(path: ".zprofile"), rc = home.appending(path: ".zshrc")
        try "export SHARED='first'\n".write(to: profile, atomically: true, encoding: .utf8)
        try "export SHARED='second'\n".write(to: rc, atomically: true, encoding: .utf8)
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: ["API_TOKEN": UUID().uuidString], updatesEnvironmentStore: false)
        let model = makeModel(service)
        model.load()

        model.sourceFilter = .process
        let readOnly = try XCTUnwrap(model.filteredVariables.first)
        let item = try XCTUnwrap(model.copyDefinitions(for: [readOnly]).first)
        let skipped = try await model.duplicate([item], names: service.copyNames(for: [readOnly.name]))
        guard case let .skipped(message) = skipped[item] else { return XCTFail("Expected read-only skip") }
        XCTAssertTrue(message.contains("只读"))
        XCTAssertFalse(message.contains(readOnly.effectiveValue))

        model.sourceFilter = .file(profile)
        let selected = model.filteredVariables
        XCTAssertEqual(model.export(selected, shell: true), "export SHARED='first'")
        let definitions = model.copyDefinitions(for: selected)
        XCTAssertEqual(definitions, [EnvironmentBatchDefinition(name: "SHARED", file: profile)])
        let result = try await model.duplicate(definitions, names: service.copyNames(for: ["SHARED"]))
        XCTAssertTrue(result.isEmpty)
        model.load()
        let copy = try XCTUnwrap(model.variables.first { $0.name == "SHARED_COPY" })
        XCTAssertEqual(copy.sources.map(\.fileURL), [profile])
        XCTAssertEqual(copy.effectiveValue, "first")
        XCTAssertEqual(try String(contentsOf: rc, encoding: .utf8), "export SHARED='second'\n")
    }

    func testCurrentAppEnvironmentIsNotDisplayed() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "inchspace-env-view-model-tests-\(UUID().uuidString)")
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "export CONFIGURED='/from-profile'\n".write(
            to: home.appending(path: ".zprofile"),
            atomically: true,
            encoding: .utf8
        )
        let service = EnvironmentVariableService(
            homeDirectory: home,
            processEnvironment: [
                "APP_ONLY": "injected",
                "CONFIGURED": "stale-process-value",
            ],
            updatesEnvironmentStore: false
        )
        let model = makeModel(service)

        model.load()

        XCTAssertEqual(model.filteredVariables.map(\.name), ["CONFIGURED"])
        let configured = try XCTUnwrap(model.filteredVariables.first)
        XCTAssertEqual(model.sources(for: configured).map(\.displayName), ["~/.zprofile"])
        XCTAssertEqual(model.displayedValue(for: configured), "/from-profile")
        XCTAssertFalse(model.sourceFilters.contains(.process))
    }
}
