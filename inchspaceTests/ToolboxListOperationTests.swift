import XCTest
@testable import inchspace

@MainActor
final class ToolboxListOperationTests: XCTestCase {
    private typealias Operation = ToolboxListOperation

    func testEveryOperationUsesStableFirstOccurrenceOrderAndPerSideStats() async throws {
        let a = "blue\r\nred\n\nblue\ryellow\nwhite\rred\nblue\n"
        let b = "white\nwhite\nred\rblack\r\ngreen\nblack"
        let cases: [(Operation, String, Int)] = [
            (.onlyA, "blue\nyellow", 2),
            (.onlyB, "black\ngreen", 2),
            (.intersection, "red\nwhite", 2),
            (.union, "blue\nred\nyellow\nwhite\nblack\ngreen", 6)
        ]
        for (operation, text, count) in cases {
            let output = try await operation.apply(a, b)
            XCTAssertEqual(output.text, text, operation.rawValue)
            XCTAssertEqual(output.count, count)
            XCTAssertEqual(output.a, .init(count: 7, duplicates: 3))
            XCTAssertEqual(output.b, .init(count: 6, duplicates: 2))
        }
    }

    func testOnlyCRAndLFSeparateLinesAndOnlyZeroByteLinesAreSkipped() async throws {
        let lines = [" ", "\t", "x", "X", " x", "x ", "x\t", "\u{FEFF}x", "a\u{2028}b", "\u{0}", "🍎"]
        let a = "\r\n\r\r\n" + lines.joined(separator: "\r\n\n") + "\r"
        let output = try await Operation.union.apply(a, "x\n\t\n🍎\n🍎\n")
        XCTAssertEqual(Array(output.text.utf8), Array(lines.joined(separator: "\n").utf8))
        XCTAssertEqual(output.count, lines.count)
        XCTAssertEqual(output.a, .init(count: lines.count, duplicates: 0))
        XCTAssertEqual(output.b, .init(count: 4, duplicates: 1))
    }

    func testCanonicallyEquivalentUnicodeLinesRemainByteDistinct() async throws {
        let composed = "\u{e9}", decomposed = "e\u{301}"
        let a = "\(decomposed)\n\(composed)\n\(decomposed)"
        let difference = try await Operation.onlyA.apply(a, composed)
        XCTAssertEqual(Array(difference.text.utf8), Array(decomposed.utf8))
        XCTAssertEqual(difference.a, .init(count: 3, duplicates: 1))
        let overlap = try await Operation.intersection.apply(a, composed)
        XCTAssertEqual(Array(overlap.text.utf8), Array(composed.utf8))
        let union = try await Operation.union.apply(composed, decomposed)
        XCTAssertEqual(union.count, 2)
        XCTAssertEqual(Array(union.text.utf8), Array("\(composed)\n\(decomposed)".utf8))
    }

    func testEmptyResultAndEmptySideAreValidButTwoEmptyInputsAreNot() async throws {
        let left = try await Operation.onlyA.apply("a\na", "")
        XCTAssertEqual(left.text, "a")
        XCTAssertEqual(left.b, .init(count: 0, duplicates: 0))
        let right = try await Operation.onlyB.apply("\r\n\n", "b")
        XCTAssertEqual(right.text, "b")
        XCTAssertEqual(right.a, .init(count: 0, duplicates: 0))
        for (operation, a, b) in [(Operation.intersection, "a", "b"), (.onlyB, "a", ""), (.onlyA, "a", "a")] {
            let output = try await operation.apply(a, b)
            XCTAssertEqual(output.text, "")
            XCTAssertEqual(output.count, 0)
        }
        for operation in Operation.allCases {
            do {
                _ = try await operation.apply("", "\n\r\n\r")
                XCTFail("Accepted two empty lists")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("非空行"))
            }
        }
    }

    func testPhysicalLineLimitIncludesBlankAndRepeatedLinesButNotFinalTerminator() async throws {
        let blank = String(repeating: "\r\n", count: Operation.lineLimit)
        let repeated = String(repeating: "x\r", count: Operation.lineLimit)
        let output = try await Operation.union.apply(blank, repeated)
        XCTAssertEqual(output.text, "x")
        XCTAssertEqual(output.a, .init(count: 0, duplicates: 0))
        XCTAssertEqual(output.b, .init(count: 100_000, duplicates: 99_999))
        XCTAssertNoThrow(try Operation.checkInput(blank + "x", side: "A"))
        for (side, a, b) in [("A", blank + "x", "ok"), ("B", "ok", repeated + "\r")] {
            do {
                _ = try await Operation.intersection.apply(a, b)
                XCTFail("Accepted too many physical lines")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("列表 \(side)"))
                XCTAssertTrue(error.localizedDescription.contains("10 万行"))
            }
        }
    }

    func testByteLimitAppliesIndependentlyAndUnionKeepsFullText() async throws {
        let a = String(repeating: "🌙", count: DeveloperToolbox.inputLimit / 4)
        let b = String(repeating: "z", count: DeveloperToolbox.inputLimit)
        let output = try await Operation.union.apply(a, b)
        XCTAssertEqual(output.text, a + "\n" + b)
        XCTAssertEqual(output.count, 2)
        XCTAssertThrowsError(try Operation.checkInput(a + "x", side: "A"))
        for (side, left, right) in [("A", a + "x", ""), ("B", "", b + "x")] {
            do {
                _ = try await Operation.onlyA.apply(left, right)
                XCTFail("Accepted oversized input")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("列表 \(side)"))
                XCTAssertTrue(error.localizedDescription.contains("2 MiB"))
            }
        }
    }

    func testCancelledOperationDoesNotReturnAResult() async {
        let work = Task { try await Operation.union.apply("a", "b") }
        work.cancel()
        do {
            _ = try await work.value
            XCTFail("Cancelled operation returned a result")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}
