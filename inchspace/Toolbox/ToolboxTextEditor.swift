import AppKit
import SwiftUI

/// A plain-text editor for source text where substitutions change the meaning of the input.
struct ToolboxTextEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String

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
        (scroll.documentView as? Editor)?.binding = nil
    }

    final class Editor: NSTextView {
        private let localUndo = UndoManager()
        override var undoManager: UndoManager? { localUndo }
        fileprivate var binding: Binding<String>?
        private var committed = ""

        fileprivate func configure() {
            drawsBackground = false
            isRichText = false
            importsGraphics = false
            allowsUndo = true
            // AppKit can perform a text undo without calling didChangeText().
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoChanged(_:)), name: name, object: localUndo)
            }
            smartInsertDeleteEnabled = false
            isAutomaticQuoteSubstitutionEnabled = false
            isAutomaticDashSubstitutionEnabled = false
            isAutomaticTextReplacementEnabled = false
            isAutomaticTextCompletionEnabled = false
            isAutomaticLinkDetectionEnabled = false
            isAutomaticDataDetectionEnabled = false
            isAutomaticSpellingCorrectionEnabled = false
            enabledTextCheckingTypes = 0
            font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            textColor = .textColor
            isVerticallyResizable = true
            isHorizontallyResizable = false
            minSize = .zero
            maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            autoresizingMask = [.width]
            textContainer?.widthTracksTextView = true
            textContainer?.lineFragmentPadding = 0
        }

        fileprivate func update(_ parent: ToolboxTextEditor, enabled: Bool) {
            // AppKit may end a composition as the page becomes disabled. Do not publish
            // that callback into a replacement draft or overwrite an active candidate.
            binding = nil
            defer { if enabled { binding = parent.$text } }
            setAccessibilityLabel(parent.label)
            if isEditable != enabled { isEditable = enabled }
            if isSelectable != enabled { isSelectable = enabled }
            let draft = parent.text
            if enabled, hasMarkedText(), draft.utf8.elementsEqual(committed.utf8) { return }
            if hasMarkedText() { unmarkText() }
            committed = draft
            guard !draft.utf8.elementsEqual(string.utf8) else { return }
            breakUndoCoalescing()
            string = draft
            localUndo.removeAllActions()
            let start = NSRange(location: 0, length: 0)
            setSelectedRange(start)
            scrollRangeToVisible(start)
        }

        override func didChangeText() {
            super.didChangeText()
            publishChanges()
        }

        /// NSTextView may ask for the legacy `NSStringPboardType` even when the
        /// pasteboard also advertises `public.utf8-plain-text`. Read the bytes
        /// ourselves so AppKit does not discard a leading BOM or normalize line
        /// endings before the binding receives the edit.
        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard isEditable else { return false }
            guard type == .string || type.rawValue == ToolboxClipboard.legacyStringType else {
                return super.readSelection(from: pasteboard, type: type)
            }
            guard let text = ToolboxClipboard.text(from: pasteboard) else { return false }
            insertText(text, replacementRange: selectedRange())
            return true
        }

        @objc private func undoChanged(_ notification: Notification) { publishChanges() }

        private func publishChanges() {
            guard let binding, isEditable, !hasMarkedText() else { return }
            let value = string
            guard !value.utf8.elementsEqual(committed.utf8), binding.wrappedValue.utf8.elementsEqual(committed.utf8) else { return }
            committed = value
            binding.wrappedValue = value
            scrollRangeToVisible(selectedRange())
        }
    }
}
