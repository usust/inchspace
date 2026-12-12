import SwiftUI
import XCTest
@testable import inchspace

final class EnvironmentTableColumnLayoutTests: XCTestCase {
    func testSortingPreservesVariableSelectionByName() {
        let rows = [EnvironmentVariableRow(id: "JAVA_HOME", value: "java", source: ".zshrc", status: "有效"),
                    EnvironmentVariableRow(id: "GOPATH", value: "go", source: ".zprofile", status: "已禁用")]
        let selectedID = rows[0].id
        for key in [\EnvironmentVariableRow.id, \.value, \.source, \.status] {
            let sorted = rows.sorted(using: KeyPathComparator(key))
            XCTAssertEqual(sorted.first { $0.id == selectedID }?.value, "java")
            XCTAssertEqual(sorted.map { $0[keyPath: key] }, rows.map { $0[keyPath: key] }.sorted(using: .localizedStandard))
        }
    }
}
