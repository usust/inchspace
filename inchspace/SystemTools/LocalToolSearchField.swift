import AppKit
import SwiftUI

/// A native search field with an explicit request for the page's Find command.
struct LocalToolSearchField: View {
    let prompt: String
    @Binding var text: String
    var focusRequest = 0
    var endEditingRequest = 0
    var findTitle: String?
    var onCancel: (() -> Void)?
    var onSubmit: (() -> Void)?
    @State private var localRequest = 0

    var body: some View {
        let field = NativeSearchField(prompt: prompt, text: $text, focusRequest: focusRequest + localRequest,
                                      endEditingRequest: endEditingRequest, onCancel: onCancel, onSubmit: onSubmit)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 300)
        if let findTitle {
            field.focusedSceneValue(\.localSearchCommand, AppCommand(findTitle, key: "f") { localRequest += 1 })
        } else {
            field
        }
    }
}

private struct NativeSearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    let focusRequest: Int
    let endEditingRequest: Int
    let onCancel: (() -> Void)?
    let onSubmit: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SearchField {
        let field = SearchField()
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        field.sendsSearchStringImmediately = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: SearchField, context: Context) {
        context.coordinator.parent = self
        field.isEnabled = context.environment.isEnabled
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.toolTip = prompt
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.lastEndRequest != endEditingRequest {
            context.coordinator.lastEndRequest = endEditingRequest
            if field.currentEditor() != nil { field.window?.makeFirstResponder(nil) }
        }
        // A destination can mount under the tools overlay. Keep its focus request
        // until the overlay is gone instead of stealing focus from tool search.
        if field.isEnabled, context.coordinator.lastRequest != focusRequest {
            context.coordinator.lastRequest = focusRequest
            field.requestFocus()
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: NativeSearchField
        var lastRequest = 0
        var lastEndRequest = 0

        init(_ parent: NativeSearchField) { self.parent = parent }

        @objc func searchChanged(_ field: NSSearchField) {
            if parent.text != field.stringValue { parent.text = field.stringValue }
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { searchChanged(field) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard control.isEnabled, !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.cancelOperation(_:)), let cancel = parent.onCancel {
                cancel()
                return true
            }
            guard command == #selector(NSResponder.insertNewline(_:)), let submit = parent.onSubmit else { return false }
            submit()
            return true
        }
    }

    final class SearchField: NSSearchField {
        private var pendingFocus = false

        func requestFocus() {
            pendingFocus = true
            guard let window else { return }
            if window.makeFirstResponder(self) { selectText(nil) }
            pendingFocus = false
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if pendingFocus { requestFocus() }
        }

        // AppKit also traverses the key-view loop while opening a window. Accept
        // explicit keyboard, pointer and accessibility focus, without starting an edit on launch.
        override func becomeFirstResponder() -> Bool {
            if pendingFocus { return super.becomeFirstResponder() }
            guard let event = NSApp.currentEvent else { return false }
            switch event.type {
            case .keyDown where event.keyCode == 48:
                return super.becomeFirstResponder()
            case .leftMouseDown where event.window === window && bounds.contains(convert(event.locationInWindow, from: nil)):
                return super.becomeFirstResponder()
            default:
                return false
            }
        }

        override func setAccessibilityFocused(_ accessibilityFocused: Bool) {
            pendingFocus = accessibilityFocused
            super.setAccessibilityFocused(accessibilityFocused)
            pendingFocus = false
        }
    }
}
