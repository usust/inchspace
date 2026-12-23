import Foundation
import XCTest
@testable import inchspace

@MainActor
final class EnvironmentReferencesTests: XCTestCase {
    private func fixture(_ content: String, process: [String: String] = [:]) throws -> (EnvironmentVariableViewModel, URL) {
        let suite = "EnvironmentReferences.\(UUID())"
        let home = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: home)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let file = home.appending(path: ".zprofile")
        try content.write(to: file, atomically: true, encoding: .utf8)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let manager = TerminalTestSupport.makeManager(preferences: TerminalPreferences(defaults: defaults), testCase: self)
        let service = EnvironmentVariableService(homeDirectory: home, processEnvironment: process, updatesEnvironmentStore: false)
        return (EnvironmentVariableViewModel(service: service, terminalManager: manager, defaults: defaults), file)
    }

    func testOnlyFileDefinitionsAreIncludedAndPrivacyStillFollowsIntermediateAssignments() async throws {
        let source = #"""
            export API_TOKEN='fixture-private-value'
            export REPEATED="$API_TOKEN:${API_TOKEN}"
            export LITERAL='$API_TOKEN'
            export ESCAPED="\$API_TOKEN"
            export DEFAULT=${API_TOKEN:-do-not-display}
            export PROCESS_USER="$PROCESS_ONLY"
            export MISSING_USER="$NOT_DECLARED"
            TEMP="$API_TOKEN"
            export VIA_TEMP="$TEMP"
            export UNRELATED='initial'
            UNRELATED=$API_TOKEN
            LATE=${API_TOKEN}
            export LATE
            # [inchspace disabled] export OFF="$API_TOKEN"
            export COVERED=$API_TOKEN
            """#
        let (model, file) = try fixture(source, process: ["PROCESS_ONLY": "inherited-value"])
        let rc = file.deletingLastPathComponent().appending(path: ".zshrc")
        try "export COVERED=other\nexport ALIAS=$REPEATED\n".write(to: rc, atomically: true, encoding: .utf8)
        model.load()
        model.sourceFilter = .file(file)
        model.searchText = "api_token"
        model.openReferences(for: ["API_TOKEN"], revision: model.referenceRevision)
        let lookup = try XCTUnwrap(model.referenceLookup)
        let report = try await lookup.snapshot.analyze(lookup.name)
        XCTAssertEqual(report.dependents.rows.map(\.id), ["COVERED", "LATE", "OFF", "REPEATED", "ALIAS"])
        XCTAssertEqual(report.dependents.directCount, 4)
        XCTAssertEqual(report.dependents.chain(to: "ALIAS")?.names, ["ALIAS", "REPEATED", "API_TOKEN"])
        XCTAssertTrue(report.dependencies.rows.isEmpty)
        XCTAssertTrue(model.isPrivate("VIA_TEMP"))
        XCTAssertTrue(model.isPrivate("ALIAS"))
        XCTAssertFalse(model.isPrivate("LITERAL"))
        XCTAssertFalse(model.isPrivate("ESCAPED"))
        for disallowed in ["fixture-private-value", "do-not-display", "inherited-value", "PROCESS_ONLY", "NOT_DECLARED", "\"TEMP\"", file.path] {
            XCTAssertFalse(String(reflecting: lookup).contains(disallowed), disallowed)
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
        XCTAssertEqual(model.sourceFilter, .file(file))
        XCTAssertEqual(model.searchText, "api_token")
    }

    func testManagedPathReceiverNeedsAnEnabledContributorAndDoesNotExposeProcessOnlyPath() async throws {
        let (model, file) = try fixture(#"""
            export TOOLS=tools
            # >>> inchspace PATH: TOOLS >>>
            # <<< inchspace PATH: TOOLS <<<
            # [inchspace disabled] export OFF=old
            # [inchspace disabled PATH] OFF
            export NEEDS_PATH=$PATH
            """#, process: ["PATH": "process-path"])
        model.load()
        let graph = model.service.fileReferences
        let tools = try await graph.analyze("TOOLS")
        XCTAssertEqual(tools.dependents.rows.map(\.id), ["PATH"])
        XCTAssertEqual(tools.dependents.chain(to: "PATH")?.usesAutomaticPath, true)
        let off = try await graph.analyze("OFF")
        XCTAssertTrue(off.dependents.rows.isEmpty)
        let needs = try await graph.analyze("NEEDS_PATH")
        XCTAssertTrue(needs.dependencies.rows.isEmpty)
        model.openReferences(for: ["PATH"], revision: model.referenceRevision)
        XCTAssertNil(model.referenceLookup)
        try "export PATH=$TOOLS\n".write(to: file.deletingLastPathComponent().appending(path: ".zshrc"), atomically: true, encoding: .utf8)
        model.load()
        let explicit = try await model.service.fileReferences.analyze("TOOLS")
        XCTAssertEqual(explicit.dependents.rows.map(\.id), ["PATH", "NEEDS_PATH"])
        XCTAssertEqual(explicit.dependents.chain(to: "NEEDS_PATH")?.names, ["NEEDS_PATH", "PATH", "TOOLS"])
    }

    func testDiamondAndShortcutGiveStableShortestPathsWithoutFalseCycles() async throws {
        let graph = EnvironmentReferences(declarations: ["R": ["C", "B", "b"], "C": ["A"], "B": ["A"], "A": [], "b": ["B"]])
        let report = try await graph.analyze("R")
        XCTAssertEqual(report.dependencies.rows.map(\.id), ["B", "C", "b", "A"])
        XCTAssertEqual(report.dependencies.rows.map(\.depth), [1, 1, 1, 2])
        XCTAssertEqual(report.dependencies.chain(to: "A")?.names, ["R", "B", "A"])
        XCTAssertNil(report.dependencies.chain(to: "R"))
        XCTAssertFalse(report.dependencies.hasCycle)
        let reverse = try await graph.analyze("A")
        XCTAssertFalse(reverse.dependents.hasCycle)
        XCTAssertEqual(reverse.dependents.chain(to: "R")?.names, ["R", "B", "A"])
    }

    func testRealCyclesAreDirectionalAndNeverCountRootOrRepeatNodes() async throws {
        let graph = EnvironmentReferences(declarations: ["ROOT": ["A"], "A": ["B"], "B": ["A"], "TAIL": ["ROOT"], "SELF": ["SELF"]])
        let report = try await graph.analyze("ROOT")
        XCTAssertTrue(report.dependencies.hasCycle)
        XCTAssertFalse(report.dependents.hasCycle)
        XCTAssertEqual(report.dependencies.rows.map(\.id), ["A", "B"])
        let loop = try await graph.analyze("A")
        XCTAssertTrue(loop.dependencies.hasCycle)
        XCTAssertTrue(loop.dependents.hasCycle)
        XCTAssertEqual(loop.dependencies.rows.map(\.id), ["B"])
        XCTAssertEqual(loop.dependents.rows.map(\.id), ["B", "ROOT", "TAIL"])
        let single = try await graph.analyze("SELF")
        XCTAssertTrue(single.dependencies.hasCycle && single.dependents.hasCycle)
        XCTAssertTrue(single.dependencies.rows.isEmpty && single.dependents.rows.isEmpty)
    }

    func testIsolationFromOtherScansDraftAndOldCallbacksAfterReloadOrScopeChange() async throws {
        let (model, file) = try fixture("export A=initial\nexport B=$A\n")
        model.load()
        let revision = model.referenceRevision
        let variable = try XCTUnwrap(model.filteredVariables.first { $0.name == "A" })
        let source = try XCTUnwrap(variable.sources.first)
        model.updateDraft(.init(value: "private-draft", exportToPath: true), name: "A", source: source)
        let drafts = model.drafts
        let changed = "export A=updated\nexport Z=$A\n"
        try changed.write(to: file, atomically: true, encoding: .utf8)
        _ = model.service.reloadEnvironment()
        model.openReferences(for: ["A"], revision: revision)
        let first = try XCTUnwrap(model.referenceLookup)
        let report = try await first.snapshot.analyze(first.name)
        XCTAssertEqual(report.dependents.rows.map(\.id), ["B"])
        XCTAssertFalse(String(reflecting: first).contains("private-draft"))
        model.newVariable()
        model.edit(variable, source: source)
        XCTAssertFalse(model.showsEditor)
        model.load()
        XCTAssertNotEqual(model.referenceRevision, first.id)
        model.closeReferences(first.id)
        model.openReferences(for: ["A"], revision: revision)
        XCTAssertNil(model.referenceLookup)
        model.openReferences(for: ["A"], revision: model.referenceRevision)
        let second = try XCTUnwrap(model.referenceLookup)
        model.closeReferences(first.id)
        XCTAssertEqual(model.referenceLookup?.id, second.id)
        let updated = try await second.snapshot.analyze(second.name)
        XCTAssertEqual(updated.dependents.rows.map(\.id), ["Z"])
        model.searchText = "Z"
        model.searchText = ""
        XCTAssertNotEqual(model.referenceRevision, second.id)
        model.closeReferences(second.id)
        model.openReferences(for: ["A"], revision: model.referenceRevision)
        let third = try XCTUnwrap(model.referenceLookup)
        model.load()
        XCTAssertNotEqual(model.referenceRevision, third.id, "Identical rows after a reload still invalidate the prior scan")
        XCTAssertEqual(model.drafts, drafts)
        XCTAssertTrue(model.draftNeedsReview(name: "A", preview: model.writePreview(name: "A", destination: file)))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), changed)
    }

    func testRequiresSingleVisibleFileDefinitionAndNoConflictingPresentation() throws {
        let (model, file) = try fixture("export A=value", process: ["PROCESS": "value"])
        try Data([0xFF, 0xFE]).write(to: file.deletingLastPathComponent().appending(path: ".bashrc"))
        func tryOpen(_ ids: Set<String> = ["A"]) { model.openReferences(for: ids, revision: model.referenceRevision) }
        tryOpen()
        XCTAssertNil(model.referenceLookup)
        model.load()
        for ids: Set<String> in [[], ["A", "STALE"], ["STALE"], ["PROCESS"]] {
            tryOpen(ids)
            XCTAssertNil(model.referenceLookup)
        }
        let variable = try XCTUnwrap(model.filteredVariables.first)
        model.sourceFilter = .process
        tryOpen(["PROCESS"])
        XCTAssertNil(model.referenceLookup)
        model.sourceFilter = .all
        model.searchText = "not-visible"
        tryOpen()
        XCTAssertNil(model.referenceLookup)
        model.searchText = ""
        model.showsEditor = true
        tryOpen()
        XCTAssertNil(model.referenceLookup)
        model.showsEditor = false
        model.showsPathManager = true
        tryOpen()
        XCTAssertNil(model.referenceLookup)
        model.showsPathManager = false
        model.pendingDeletion = variable
        tryOpen()
        XCTAssertNil(model.referenceLookup)
        model.pendingDeletion = nil
        tryOpen()
        XCTAssertEqual(model.referenceLookup?.snapshot.incomplete, true)
    }

    func testLongChainHasBoundedPreviewAndCooperativeCancellation() async throws {
        var declarations: [String: Set<String>] = ["N0": []]
        for n in 1..<20_000 { declarations["N\(n)"] = ["N\(n - 1)"] }
        let graph = EnvironmentReferences(declarations: declarations)
        XCTAssertFalse(graph.tooLarge)
        let report = try await graph.analyze("N0")
        XCTAssertEqual(report.dependents.rows.count, 19_999)
        XCTAssertEqual(report.dependents.rows.last?.depth, 19_999)
        let chain = try XCTUnwrap(report.dependents.chain(to: "N19999"))
        XCTAssertEqual(chain.names, ["N19999", "N19998", "N19997", "N19996", "N3", "N2", "N1", "N0"])
        XCTAssertEqual(chain.omitted, 19_992)
        XCTAssertEqual(report.dependents.chain(to: "N7")?.omitted, 0)
        XCTAssertEqual(report.dependents.chain(to: "N8")?.omitted, 1)
        let task = Task { try await graph.analyze("N0") }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        declarations["EXTRA"] = []
        XCTAssertTrue(EnvironmentReferences(declarations: declarations).tooLarge)
    }

    func testBudgetsIncludeOnlyDistinctPathEdgesAndCountTheirBytes() {
        let targets = Set((0..<100).map { "T\($0)" })
        var declarations = Dictionary(uniqueKeysWithValues: targets.map { ($0, Set<String>()) })
        for index in 0..<999 { declarations["V\(index)"] = targets }
        declarations["PATH"] = targets
        XCTAssertFalse(EnvironmentReferences(declarations: declarations, pathContributors: ["T0"]).tooLarge)
        XCTAssertTrue(EnvironmentReferences(declarations: declarations, pathContributors: ["V0"]).tooLarge)
        let long = String(repeating: "L", count: 4_096)
        declarations = [long: []]
        for index in 1_000..<3_042 { declarations["V\(index)"] = [long] }
        XCTAssertFalse(EnvironmentReferences(declarations: declarations).tooLarge)
        XCTAssertTrue(EnvironmentReferences(declarations: declarations, pathContributors: [long]).tooLarge)
        XCTAssertTrue(EnvironmentReferences(declarations: [long + "X": []]).tooLarge)
    }
}
