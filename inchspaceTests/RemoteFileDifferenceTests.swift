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
        #expect(!crlf.escapesLiteralMarkers)
        let content = String(repeating: "标题🏠", count: 6000)
        let long = try await RemoteTextDifference.compare(remote: Data(content.utf8), local: Data((content + "!").utf8))
        #expect(long.segmented && long.remote.joined() == content && long.local.joined() == content + "!")
        #expect(!long.hunks.isEmpty)
        let many = (1...4000).map { "\($0)" }.joined(separator: "\n")
        let large = try await RemoteTextDifference.compare(remote: Data(many.utf8), local: Data(("start\n" + many + "\nend").utf8))
        #expect(large.hunks == [0, 4001])
        #expect(large.counts[.added] == 2)
    }

    @Test func literalMarkersAreDistinctFromControlCharactersAndEmptyLines() async throws {
        let remote = Data("␍\ncommon\n↵\nend".utf8)
        let local = Data("\r\ncommon\n\nend".utf8)
        let diff = try await RemoteTextDifference.compare(remote: remote, local: local)
        #expect(diff.escapesLiteralMarkers)
        #expect(diff.remote == ["⟦␍⟧", "common", "⟦↵⟧", "end"])
        #expect(diff.local == ["␍", "common", "", "end"])
        #expect(diff.hunks == [0, 2])
        #expect(diff.counts[.changed] == 2)
    }

    @Test func literalBracketsAndPathsStayUnambiguousOnBothSides() async throws {
        let path = #"C:\project\n\r\⟦file⟧"#
        let plain = try await RemoteTextDifference.compare(remote: Data((path + "\r").utf8), local: Data(path.utf8))
        #expect(!plain.escapesLiteralMarkers)
        #expect(plain.remote == [path + "␍"])
        #expect(plain.local == [path])

        let remote = Data((path + "\n⟦\r⟧").utf8)
        let local = Data((path + "\n⟦␍⟧\n␍").utf8)
        let escaped = try await RemoteTextDifference.compare(remote: remote, local: local)
        #expect(escaped.escapesLiteralMarkers)
        #expect(escaped.remote == [#"C:\project\n\r\⟦⟦file⟧"#, "⟦⟦␍⟧"])
        #expect(escaped.local == [#"C:\project\n\r\⟦⟦file⟧"#, "⟦⟦⟦␍⟧⟧", "⟦␍⟧"])
        #expect(escaped.rows.map(\.kind) == [.same, .changed, .added])
    }

    @Test func segmentedLineBreaksAndLiteralArrowsRemainDistinctAtChunkBoundaries() async throws {
        let prefix = String(repeating: "x", count: 1023)
        let suffix = String(repeating: "标题", count: 800)
        let plain = prefix + "\r\n⟦\r\n⟧" + suffix
        let unescaped = try await RemoteTextDifference.compare(remote: Data(plain.utf8), local: Data())
        #expect(unescaped.segmented && !unescaped.escapesLiteralMarkers)
        #expect(unescaped.remote.joined() == prefix + "␍↵⟦␍↵⟧" + suffix)

        let text = prefix + "↵\u{FE0F}\r\n⟦\n⟧" + suffix
        let diff = try await RemoteTextDifference.compare(remote: Data(text.utf8), local: Data(text.utf8))
        #expect(diff.segmented && diff.escapesLiteralMarkers)
        #expect(diff.remote.joined() == prefix + "⟦↵⟧\u{FE0F}␍↵⟦⟦↵⟧" + suffix)
        #expect(diff.remote == diff.local)
        #expect(diff.hunks.isEmpty)
    }
}
