import Foundation
import XCTest
@testable import inchspace

@MainActor
final class EnvironmentVariableViewModelTests: XCTestCase {
    func testDuplicateRespectsSourceFilterAndReportsProcessOnlyWithoutItsValue() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "environment-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appending(path: ".zprofile"), rc = home.appending(path: ".zshrc")
        try "export SHARED='first'\n".write(to: profile, atomically: true, encoding: .utf8)
        try "export SHARED='second'\n".write(to: rc, atomically: true, encoding: .utf8)
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: ["API_TOKEN": UUID().uuidString], updatesEnvironmentStore: false)
        let model = EnvironmentVariableViewModel(service: service, terminalManager: TerminalManager())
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
        let model = EnvironmentVariableViewModel(service: service, terminalManager: TerminalManager())

        model.load()

        XCTAssertEqual(model.filteredVariables.map(\.name), ["CONFIGURED"])
        let configured = try XCTUnwrap(model.filteredVariables.first)
        XCTAssertEqual(model.sources(for: configured).map(\.displayName), ["~/.zprofile"])
        XCTAssertEqual(model.displayedValue(for: configured), "/from-profile")
        XCTAssertFalse(model.sourceFilters.contains(.process))
    }
}
