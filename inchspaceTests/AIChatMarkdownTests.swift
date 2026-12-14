import Foundation
import SwiftUI
import XCTest
@testable import inchspace

final class AIChatMarkdownTests: XCTestCase {
    func testHeadingInlineStylesAndNestedList() throws {
        let blocks = AIChatMarkdown.parse("""
        ## **标题** *斜体* `inline`

        > 一段引用
        > 下一行

        3. 第三点
           - 细节
        4. 第四点
        """)
        guard case .prose(let heading, let level) = blocks.first?.content else { return XCTFail("缺少标题") }
        XCTAssertEqual(level, 2)
        XCTAssertEqual(String(heading.characters), "标题 斜体 inline")
        let styles = heading.runs.compactMap(\.inlinePresentationIntent)
        XCTAssertTrue(styles.contains(.stronglyEmphasized))
        XCTAssertTrue(styles.contains(.emphasized))
        XCTAssertTrue(styles.contains(.code))
        let quote = try XCTUnwrap(blocks.first { $0.quoted })
        guard case .prose(let text, _) = quote.content else { return XCTFail("缺少引用文本") }
        XCTAssertEqual(String(text.characters), "一段引用\n下一行")
        XCTAssertEqual(blocks.compactMap(\.marker), ["3.", "•", "4."])
        XCTAssertEqual(blocks.suffix(3).map(\.indent), [1, 2, 1])
    }

    func testTablePreservesAlignmentInlineStylesAndEmptyCells() {
        let blocks = AIChatMarkdown.parse("""
        | 键 | 值 | 备注 |
        | :--- | :---: | ---: |
        | `foo` | | **三** |
        | | | |
        | | 结束<br>换行 | |

        后续正文
        """)
        guard case .table(let table) = blocks.first?.content else { return XCTFail("缺少表格") }
        XCTAssertEqual(table.columns.map(\.alignment), [.left, .center, .right])
        XCTAssertEqual(table.rows.map { $0.map { String($0.characters) } }, [
            ["键", "值", "备注"], ["foo", "", "三"], ["", "", ""], ["", "结束\n换行", ""]
        ])
        XCTAssertTrue(table.rows[1][0].runs.first?.inlinePresentationIntent?.contains(.code) == true)
        XCTAssertTrue(table.rows[1][2].runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        XCTAssertEqual(blocks.count, 2)
    }

    func testStreamingAndClosedFencesHaveTheSameCopyableText() {
        let code = "    let title = \"你好 👋\"\n\n    // **原文**\n    print(title)  "
        let source = "```swift extra\n" + code
        for input in [source, source + "\n```"] {
            guard case .code(let language, let text) = AIChatMarkdown.parse(input).first?.content else {
                return XCTFail("代码块应当在收到结束标记前显示")
            }
            XCTAssertEqual(language, "swift")
            XCTAssertEqual(String(text.characters), code)
            XCTAssertGreaterThanOrEqual(Set(text.runs.compactMap { $0.foregroundColor as Color? }).count, 3)
        }
    }

    func testCodeDoesNotParseMarkdownOrLinks() {
        let input = "~~~python\n# [link](https://example.com)\nprint('Hello')\n\n~~~"
        guard case .code(_, let text) = AIChatMarkdown.parse(input).first?.content else { return XCTFail("缺少代码") }
        XCTAssertEqual(String(text.characters), "# [link](https://example.com)\nprint('Hello')\n")
        XCTAssertTrue(text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
    }

    @MainActor
    func testCopyOnlyWritesCodeToAnIsolatedPasteboard() throws {
        let code = "    let name = \"寸空间\"\n    print(name)  "
        guard case .code(let language, let text) = AIChatMarkdown.parse("```swift\n\(code)\n```").first?.content else {
            return XCTFail("缺少代码块")
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(AIChatCodeBlockView(language: language, text: text).copyCode(to: board))
        XCTAssertEqual(board.string(forType: .string), code)
    }

    func testOnlyWebLinksAreInteractiveAndImagesAreNeverLoaded() {
        let input = "[网页](https://example.com) [文件](file:///tmp/example) [工具](custom://open) ![图片](https://example.com/a.png)"
        guard case .prose(let text, _) = AIChatMarkdown.parse(input).first?.content else { return XCTFail("缺少正文") }
        XCTAssertEqual(String(text.characters), "网页 文件 工具 图片")
        XCTAssertEqual(text.runs.compactMap { $0.link?.absoluteString }, ["https://example.com"])
        XCTAssertTrue(text.runs.allSatisfy { $0.imageURL == nil })
    }
}
