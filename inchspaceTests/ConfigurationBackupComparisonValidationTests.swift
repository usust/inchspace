import Foundation
import XCTest
@testable import inchspace

@MainActor
final class ConfigurationBackupComparisonValidationTests: XCTestCase {
    private func directory(_ path: String) -> LaunchItem {
        LaunchItem(name: "目录", category: .directory, target: .directory(path: path))
    }

    private func baseData() throws -> Data {
        let first = directory("/tmp/first")
        let second = directory("/tmp/second")
        return try ConfigurationBackup(library: LaunchpadLibrary(items: [first, second]),
                                       preferences: .init(hidesAfterOpen: true, windowPosition: .lastPosition),
                                       appVersion: "1.0").encoded()
    }

    private func mutate(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func mutateLibraryItem(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        try mutate(data) { object in
            var payload = object["payload"] as! [String: Any]
            var library = payload["library"] as! [String: Any]
            var items = library["items"] as! [[String: Any]]
            var item = items[1]
            change(&item)
            items[1] = item
            library["items"] = items
            payload["library"] = library
            object["payload"] = payload
        }
    }

    func testComparisonRejectsMalformedVersionSectionsAndPathTargetsWithoutReadingTargets() async throws {
        let data = try baseData()
        let duplicate = try mutateLibraryItem(data) { item in
            item["target"] = ["directory": ["path": "/tmp/./first"]]
        }
        let invalidPath = try mutateLibraryItem(data) { item in
            item["target"] = ["directory": ["path": "relative/first"]]
        }
        let duplicateAfterTraversal = try mutateLibraryItem(data) { item in
            item["target"] = ["directory": ["path": "/tmp//second/../first/"]]
        }
        let wrongSchema = try mutate(data) { $0["schemaVersion"] = 3 }
        let wrongVersion = try mutate(data) { object in
            var payload = object["payload"] as! [String: Any]
            var library = payload["library"] as! [String: Any]
            library["version"] = 999
            payload["library"] = library
            object["payload"] = payload
        }
        let wrongSections = try mutate(data) { object in
            object["schemaVersion"] = 2
            object["includedSections"] = ["library"]
        }
        for invalid in [duplicate, duplicateAfterTraversal, invalidPath, wrongSchema, wrongVersion, wrongSections] {
            do {
                _ = try await ConfigurationBackup.comparisonSnapshot(from: invalid)
                XCTFail("Malformed comparison input was accepted")
            } catch {
                XCTAssertFalse(String(describing: error).contains("/tmp"))
            }
        }
    }

    func testComparisonPathKeyIsPureStringAndDoesNotInferPrivateAliases() async throws {
        let data = try mutateLibraryItem(baseData()) { item in
            item["target"] = ["directory": ["path": "/private/tmp/first"]]
        }
        let snapshot = try await ConfigurationBackup.comparisonSnapshot(from: data)
        XCTAssertEqual(snapshot.sections, [.library, .preferences])
    }
}
