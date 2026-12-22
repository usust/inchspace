import Foundation
import Testing
@testable import inchspace

struct RemoteFileDifferenceTests {
    @Test func consecutiveEditsAndIndependentHunksAreAlignedAcrossBothSides() async throws {
        let remote = Data("start\nold\nsame\nremoved\nsame again\nend".utf8)
        let local = Data("start\nnew\nsame\nsame again\nadded\nend".utf8)
        let result = try await RemoteTextDifference.compare(remote: remote, local: local)
        #expect(result.rows.map(\.kind) == [.same, .changed, .same, .removed, .same, .added, .same])
        #expect(result.hunks == [1, 3, 5])
        #expect(result.rows.compactMap(\.remote) == Array(result.remote.indices))
        #expect(result.rows.compactMap(\.local) == Array(result.local.indices))
    }

    @Test func longInputsAndLineEndingsNeverDisappear() async throws {
        let crlf = try await RemoteTextDifference.compare(remote: Data("old\r\n".utf8), local: Data("old\n".utf8))
        #expect(crlf.counts[.changed] == 1 && crlf.remote.first == "old␍")
        let content = String(repeating: "标题🏠", count: 6000)
        let long = try await RemoteTextDifference.compare(remote: Data(content.utf8), local: Data((content + "!").utf8))
        #expect(long.segmented && long.remote.joined() == content && long.local.joined() == content + "!")
        #expect(!long.hunks.isEmpty)
        let many = (1...4000).map { "\($0)" }.joined(separator: "\n")
        let large = try await RemoteTextDifference.compare(remote: Data(many.utf8), local: Data(("start\n" + many + "\nend").utf8))
        #expect(large.hunks == [0, 4001])
        #expect(large.counts[.added] == 2)
    }
}
