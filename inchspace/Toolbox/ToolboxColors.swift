import SwiftUI

/// Use the same opaque 8-bit sRGB channels for the preview, CSS and contrast calculation.
struct ToolboxRGB: Equatable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    init?(hex: String) {
        guard hex.utf8.count <= ToolboxColors.inputLimit else { return nil }
        let text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.first == 35 else { return nil }
        let digits = text.utf8.dropFirst()
        guard digits.count == 3 || digits.count == 6, digits.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        let bytes = digits.count == 3 ? digits.flatMap { [$0, $0] } : Array(digits)
        guard let number = UInt32(String(decoding: bytes, as: UTF8.self), radix: 16) else { return nil }
        red = UInt8(number >> 16)
        green = UInt8((number >> 8) & 255)
        blue = UInt8(number & 255)
    }

    init?(color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB), rgb.alphaComponent == 1 else { return nil }
        func byte(_ component: CGFloat) -> UInt8? {
            guard component.isFinite else { return nil }
            return UInt8((min(1, max(0, component)) * 255).rounded())
        }
        guard let r = byte(rgb.redComponent), let g = byte(rgb.greenComponent), let b = byte(rgb.blueComponent) else { return nil }
        red = r
        green = g
        blue = b
    }

    var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }
    var css: String { "rgb(\(red), \(green), \(blue))" }
    var color: Color { Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255) }

    // WCAG 2.2 relative luminance of sRGB text and background.
    var luminance: Double {
        func linear(_ channel: UInt8) -> Double {
            let s = Double(channel) / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

struct ToolboxContrast: Equatable {
    enum Size: String, CaseIterable {
        case regular = "普通文字", large = "大字"
        var aa: Double { self == .regular ? 4.5 : 3 }
        var aaa: Double { self == .regular ? 7 : 4.5 }
    }

    let ratio: Double

    init(_ foreground: ToolboxRGB, _ background: ToolboxRGB) {
        let first = foreground.luminance, second = background.luminance
        ratio = (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    var displayRatio: String {
        // Keep near misses distinguishable when two-decimal rounding would show a passing ratio.
        let rounded = (ratio * 100).rounded() / 100
        let prefix = [3.0, 4.5, 7.0].contains(rounded) && ratio < rounded ? "< " : ""
        return prefix + String(format: "%.2f", rounded) + ":1"
    }

    func meets(_ threshold: Double) -> Bool { ratio >= threshold }
}

@Observable final class ToolboxColors {
    enum Side: String { case foreground = "前景色", background = "背景色" }
    enum Format: String { case hex = "HEX", rgb = "RGB" }

    struct Draft: Equatable {
        var text = ""
        var error: String?
        var color: ToolboxRGB? { error == nil ? ToolboxRGB(hex: text) : nil }
        var hint: String {
            if let error { return error }
            return text.isEmpty ? "输入色值或点击色块选色" : "请输入 #RGB 或 #RRGGBB"
        }
    }

    static let inputLimit = 64
    private(set) var foreground = Draft(text: "#1D4ED8")
    private(set) var background = Draft(text: "#FFFFFF")
    private(set) var editorID = UUID()

    func draft(_ side: Side) -> Draft { side == .foreground ? foreground : background }

    func textBinding(for side: Side) -> Binding<String> {
        let id = editorID
        return Binding(get: { self.draft(side).text }, set: { text in
            guard self.editorID == id else { return }
            if text.utf8.count > Self.inputLimit {
                self.detach()
                self.update(Draft(error: "输入过长，请输入 3 或 6 位色值"), on: side)
            } else {
                self.update(Draft(text: text), on: side)
            }
        })
    }

    func pick(_ color: NSColor, for side: Side, editor: UUID) {
        guard editor == editorID else { return }
        guard let rgb = ToolboxRGB(color: color) else {
            update(Draft(error: "请选择不透明的 sRGB 颜色"), on: side)
            return
        }
        update(Draft(text: rgb.hex), on: side)
    }

    func copyValue(for side: Side, format: Format, editor: UUID) -> String? {
        guard editorID == editor, let color = draft(side).color else { return nil }
        return format == .hex ? color.hex : color.css
    }

    private func update(_ draft: Draft, on side: Side) {
        if side == .foreground { foreground = draft } else { background = draft }
    }

    func swap() {
        guard foreground.color != nil, background.color != nil else { return }
        detach()
        (foreground, background) = (background, foreground)
    }

    func clear() {
        detach()
        foreground = Draft()
        background = Draft()
    }

    func detach() { editorID = UUID() }
}
