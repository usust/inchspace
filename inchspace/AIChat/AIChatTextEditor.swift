import AppKit
import SwiftUI

/// The composer owns its undo stack, separate from the window and other conversations.
struct AIChatTextEditor: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    @Binding var isComposing: Bool
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = Editor(frame: scroll.contentView.bounds)
        editor.configure()
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? Editor)?.update(self, enabled: context.environment.isEnabled)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? Editor)?.composer = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: Editor.height(for: text, width: width))
    }

    final class Editor: NSTextView {
        private static let editorFont = NSFont.systemFont(ofSize: 15)
        private static let inset = NSSize(width: 1, height: 3)
        private let localUndo = UndoManager()
        override var undoManager: UndoManager? { localUndo }
        fileprivate var composer: AIChatTextEditor?
        private var requestedFocus = false

        func configure() {
            drawsBackground = false
            isRichText = false
            importsGraphics = false
            allowsUndo = true
            isAutomaticQuoteSubstitutionEnabled = false
            isAutomaticDashSubstitutionEnabled = false
            isAutomaticTextReplacementEnabled = false
            isAutomaticSpellingCorrectionEnabled = false
            isAutomaticTextCompletionEnabled = false
            font = Self.editorFont
            textColor = .textColor
            textContainerInset = Self.inset
            isVerticallyResizable = true
            isHorizontallyResizable = false
            minSize = NSSize(width: 0, height: 44)
            maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            autoresizingMask = [.width]
            textContainer?.widthTracksTextView = true
            textContainer?.lineFragmentPadding = 0
            setAccessibilityIdentifier("aiChat.messageInput")
            setAccessibilityLabel("输入问题")
            setAccessibilityHelp("按回车发送，按 Shift 加回车换行")
        }

        static func height(for text: String, width: CGFloat) -> CGFloat {
            // A trailing empty line still needs room for the insertion point.
            let sample = text.last?.isNewline == true ? text + " " : text
            let rect = (sample as NSString).boundingRect(
                with: NSSize(width: max(1, width - inset.width * 2), height: 168),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: editorFont]
            )
            return min(168, max(44, ceil(rect.height) + inset.height * 2))
        }

        func update(_ parent: AIChatTextEditor, enabled: Bool) {
            if composer?.placeholder != parent.placeholder { needsDisplay = true }
            composer = parent
            if isEditable != enabled {
                isEditable = enabled
                isSelectable = enabled
            }
            if !hasMarkedText(), string != parent.text {
                breakUndoCoalescing()
                string = parent.text
                localUndo.removeAllActions()
                let end = NSRange(location: string.utf16.count, length: 0)
                setSelectedRange(end)
                // A newly restored draft can arrive before the scroll view has a width.
                DispatchQueue.main.async { [weak self] in
                    guard let self, selectedRange() == end else { return }
                    scrollRangeToVisible(end)
                }
            }
            if enabled, requestedFocus != parent.isFocused {
                requestedFocus = parent.isFocused
                updateFocus()
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, let composer else { return }
            (composer.placeholder as NSString).draw(at: textContainerOrigin, withAttributes: [
                .font: Self.editorFont, .foregroundColor: NSColor.placeholderTextColor,
            ])
        }

        // Marked text can change without didChangeText. Keep draft actions disabled
        // until the input method has committed or abandoned its provisional range.
        override func setMarkedText(_ text: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(text, selectedRange: selectedRange, replacementRange: replacementRange)
            reportComposition()
        }

        override func unmarkText() {
            super.unmarkText()
            reportComposition()
        }

        private func reportComposition() {
            guard let composer, composer.isComposing != hasMarkedText() else { return }
            composer.isComposing = hasMarkedText()
        }

        override func didChangeText() {
            super.didChangeText()
            needsDisplay = true
            reportComposition()
            if !hasMarkedText(), let composer, composer.text != string { composer.text = string }
        }

        override func keyDown(with event: NSEvent) {
            // Check before AppKit dispatches the key. The input method may commit the
            // marked range and clear hasMarkedText() during this same Return event.
            guard isEditable, !hasMarkedText(), let composer,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 36, 76: // Return and keypad Enter
                if event.modifierFlags.contains(.shift) { insertNewline(nil) }
                else if !event.isARepeat, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    composer.onSubmit()
                }
            case 53: // Escape
                composer.onCancel()
            default:
                super.keyDown(with: event)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if requestedFocus { updateFocus() }
        }

        private func updateFocus() {
            guard let window, isEditable else { return }
            if requestedFocus { window.makeFirstResponder(self) }
            else if window.firstResponder === self { window.makeFirstResponder(nil) }
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            reportFocusChange()
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            reportFocusChange()
            return true
        }

        private func reportFocusChange() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let composer else { return }
                requestedFocus = window.firstResponder === self
                if composer.isFocused != requestedFocus { composer.isFocused = requestedFocus }
            }
        }
    }
}
