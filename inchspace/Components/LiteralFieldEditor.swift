import AppKit

/// Use a private editor for fields where AppKit must leave the input untouched.
/// The window's shared editor can run pending data detectors synchronously on blur.
final class LiteralFieldEditor: NSTextView {
    var onSubmit: (() -> Void)?

    convenience init(allowsUndo: Bool) {
        self.init(frame: .zero)
        isFieldEditor = true
        isRichText = false
        self.allowsUndo = allowsUndo
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        enabledTextCheckingTypes = 0
    }

    // A calculator must keep the insertion point after the result on Return.
    // Standard field submission ends editing and selects the entire result again.
    override func insertNewline(_ sender: Any?) {
        guard !hasMarkedText(), let onSubmit else { return super.insertNewline(sender) }
        onSubmit()
    }
}
