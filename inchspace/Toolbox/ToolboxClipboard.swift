import AppKit

/// Text clipboard access for the developer tools.
///
/// AppKit's `NSPasteboard.string(forType:)` and `String(data:encoding:)` both
/// treat an initial UTF-8 BOM as an encoding marker and remove it. The tools
/// compare and transform source bytes, so that marker is part of the input and
/// must survive alongside CR and LF exactly as it was pasted.
enum ToolboxClipboard {
    /// The type passed by NSTextView on the legacy text paste path. It is
    /// different from `NSPasteboard.PasteboardType.string` on current macOS.
    static let legacyStringType = "NSStringPboardType"

    /// Reads the text representation without normalizing UTF-8 or line endings.
    /// Invalid UTF-8 returns `nil` rather than silently changing source bytes.
    /// If a producer does not expose the modern data representation, fall back
    /// to AppKit's text value for compatibility with text-only pasteboard items.
    static func text(from pasteboard: NSPasteboard) -> String? {
        if let data = pasteboard.data(forType: .string) {
            // `String(validating:as:)` is strict and, unlike String(data:encoding:),
            // keeps a leading U+FEFF in the resulting String.
            return String(validating: data, as: UTF8.self)
        }
        return pasteboard.string(forType: .string)
    }
}
