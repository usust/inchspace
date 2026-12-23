import AppKit
import XCTest
@testable import inchspace

@MainActor
final class ToolboxColorsTests: XCTestCase {
    func testShortAndLongHexUseOnlyOpaqueASCIIChannels() throws {
        let value = try XCTUnwrap(ToolboxRGB(hex: " \t#aBc\r\n"))
        XCTAssertEqual(value, ToolboxRGB(hex: "#AABBCC"))
        XCTAssertEqual(value.hex, "#AABBCC")
        XCTAssertEqual(value.css, "rgb(170, 187, 204)")
        XCTAssertEqual(ToolboxRGB(hex: "#00090A")?.hex, "#00090A")
        for text in ["", "#", "fff", "123456", "#0011", "#FFFFFFFF", "#A BC", "#ＦＦＦ", "＃abc", "#12G",
                     "#+01", "#-01", "#\u{200B}12", "#12\0", "#123\u{301}", String(repeating: " ", count: 80) + "#fff"] {
            XCTAssertNil(ToolboxRGB(hex: text), text)
        }
    }

    func testColorPanelConvertsGamutAndQuantizesBeforeComputing() throws {
        let gray = try XCTUnwrap(ToolboxRGB(color: NSColor(white: 0.5, alpha: 1)))
        XCTAssertEqual(gray.red, gray.green)
        XCTAssertEqual(gray.green, gray.blue)
        XCTAssertEqual(ToolboxRGB(color: NSColor(srgbRed: 0.5, green: 0.1, blue: 0, alpha: 1))?.hex, "#801A00")
        XCTAssertNil(ToolboxRGB(color: NSColor(srgbRed: 0.5, green: 0, blue: 0, alpha: 0.5)))
        let p3 = NSColor(displayP3Red: 1, green: 0.5, blue: 0, alpha: 1)
        let converted = try XCTUnwrap(ToolboxRGB(color: p3))
        XCTAssertEqual(converted.red, 255)
        XCTAssertEqual(converted.blue, 0)
        XCTAssertLessThan(converted.green, 128)
        for index in 0...255 {
            let rgb = try XCTUnwrap(ToolboxRGB(hex: String(format: "#%02X%02X%02X", index, 255 - index, index / 2)))
            XCTAssertEqual(ToolboxRGB(color: NSColor(rgb.color)), rgb)
        }
    }

    func testWCAGLinearizationAndContrastAreSymmetric() throws {
        let black = try XCTUnwrap(ToolboxRGB(hex: "#000")), white = try XCTUnwrap(ToolboxRGB(hex: "#fff"))
        XCTAssertEqual(ToolboxContrast(black, white).ratio, 21, accuracy: 1e-12)
        XCTAssertEqual(ToolboxContrast(white, black).displayRatio, "21.00:1")
        XCTAssertEqual(ToolboxContrast(white, white).ratio, 1)
        XCTAssertEqual(try XCTUnwrap(ToolboxRGB(hex: "#0A0A0A")).luminance, (10.0 / 255) / 12.92, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(ToolboxRGB(hex: "#0B0B0B")).luminance, 0.003346535763899161, accuracy: 1e-12)
        for (hex, expected) in [("#F00", 0.2126), ("#0F0", 0.7152), ("#00F", 0.0722)] {
            let rgb = try XCTUnwrap(ToolboxRGB(hex: hex))
            XCTAssertEqual(rgb.luminance, expected, accuracy: 1e-12)
            XCTAssertEqual(ToolboxContrast(rgb, white), ToolboxContrast(white, rgb))
        }
    }

    func testNeverRoundsAMissIntoAPassingRatio() throws {
        let white = try XCTUnwrap(ToolboxRGB(hex: "#fff"))
        for (hex, target, expected, label) in [("#0099FF", 3.0, 2.99978868, "< 3.00:1"),
                                                ("#006FFB", 4.5, 4.49988809, "< 4.50:1"),
                                                ("#004ED0", 7.0, 6.99867258, "< 7.00:1")] {
            let contrast = ToolboxContrast(try XCTUnwrap(ToolboxRGB(hex: hex)), white)
            XCTAssertEqual(contrast.ratio, expected, accuracy: 1e-7)
            XCTAssertEqual(contrast.displayRatio, label)
            XCTAssertFalse(contrast.meets(target))
            XCTAssertTrue(contrast.meets(contrast.ratio))
        }
        for (hex, checks) in [("#777", [false, false, true, false]), ("#767676", [true, false, true, true]),
                              ("#595959", [true, true, true, true]), ("#FFF", [false, false, false, false])] {
            let contrast = ToolboxContrast(try XCTUnwrap(ToolboxRGB(hex: hex)), white)
            XCTAssertEqual(ToolboxContrast.Size.allCases.flatMap { [contrast.meets($0.aa), contrast.meets($0.aaa)] }, checks)
        }
    }

    func testEditingAndStalePanelUpdatesCannotCrossClearSwapOrToolChanges() throws {
        let toolbox = DeveloperToolbox()
        toolbox.input = "[1]"
        toolbox.mode = .colors
        let model = toolbox.colors
        let original = model.editorID
        let field = model.textBinding(for: .foreground)
        field.wrappedValue = "#abc"
        XCTAssertEqual(model.foreground.text, "#abc")
        XCTAssertEqual(model.copyValue(for: .foreground, format: .hex, editor: original), "#AABBCC")
        XCTAssertEqual(model.copyValue(for: .foreground, format: .rgb, editor: original), "rgb(170, 187, 204)")
        field.wrappedValue = "#abcd"
        XCTAssertNil(model.copyValue(for: .foreground, format: .hex, editor: original))
        XCTAssertEqual(model.copyValue(for: .background, format: .hex, editor: original), "#FFFFFF")
        model.swap()
        XCTAssertEqual(model.editorID, original)
        field.wrappedValue = "#abc123"
        model.swap()
        field.wrappedValue = "#123"
        model.pick(.black, for: .background, editor: original)
        XCTAssertNil(model.copyValue(for: .foreground, format: .hex, editor: original))
        XCTAssertEqual(model.foreground.text, "#FFFFFF")
        XCTAssertEqual(model.background.text, "#abc123")
        let second = model.editorID
        model.pick(.black, for: .foreground, editor: second)
        XCTAssertEqual(model.foreground.text, "#000000")
        toolbox.mode = .json
        model.pick(.white, for: .background, editor: second)
        XCTAssertEqual(toolbox.input, "[1]")
        toolbox.mode = .colors
        XCTAssertEqual(model.background.text, "#abc123")
        let third = model.editorID
        model.clear()
        model.pick(.black, for: .foreground, editor: third)
        XCTAssertTrue(model.foreground.text.isEmpty && model.background.text.isEmpty)
        XCTAssertEqual(toolbox.json, "[1]")
    }

    func testOversizeAndTransparentInputsLeaveNoStaleResults() {
        let model = ToolboxColors()
        let old = model.editorID
        model.textBinding(for: .foreground).wrappedValue = String(repeating: "💡", count: 100_000)
        XCTAssertNotEqual(old, model.editorID)
        XCTAssertNotNil(model.foreground.error)
        XCTAssertNil(model.foreground.color)
        model.pick(.clear, for: .background, editor: model.editorID)
        XCTAssertNotNil(model.background.error)
        XCTAssertNil(model.copyValue(for: .background, format: .rgb, editor: model.editorID))
        model.textBinding(for: .foreground).wrappedValue = "#fff"
        XCTAssertNil(model.foreground.error)
        XCTAssertEqual(model.foreground.color?.hex, "#FFFFFF")
    }

    func testSearchInBothEntrypointsKeepsHexCalculatorAndColorCheckingDistinct() {
        let index = WorkspaceSearchIndex()
        let catalog = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["配色检查", "颜色对比度", "WCAG", "contrast", "sRGB", "前景色", "HEX 颜色", "颜色HEX", "css", "RGB"] {
            XCTAssertEqual(index.matches(term, entries: catalog, kind: .tool).first?.id, .toolboxMode(.colors), term)
            XCTAssertEqual(SettingsSearchEntry.matches(term).first?.target, .toolboxMode(.colors), term)
        }
        for query in ["HEX", "hex"] {
            XCTAssertEqual(index.matches(query, entries: catalog, kind: .tool).first?.id, .tool(.radixCalculator))
            XCTAssertEqual(OverviewToolLibrary.matches(query).first, .radixCalculator)
            XCTAssertEqual(SettingsSearchEntry.matches(query).first?.target, .tool(.radixCalculator))
        }
        XCTAssertEqual(SettingsSearchEntry.matches("HexJuly").first?.petQuery, "HexJuly")
        XCTAssertEqual(SettingsSearchEntry.matches("排除应用").first?.petQuery, "排除应用")
    }
}
