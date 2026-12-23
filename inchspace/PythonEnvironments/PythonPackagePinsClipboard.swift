import AppKit

@MainActor
extension PythonPackageRequirements.Pins {
    @discardableResult
    func copy(to pasteboard: NSPasteboard, ifCurrent: () -> Bool) -> Bool {
        guard ifCurrent(), total > 0, issues.isEmpty, lines.count == total,
              let text, !text.isEmpty else { return false }
        return PrivateTextClipboard.write(text, to: pasteboard)
    }
}
