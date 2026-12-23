import SwiftUI

/// SwiftUI can route ⌘G and ⇧⌘G to the same button. Attach once to the
/// active search controls and return false at the ends of the results.
struct FindNavigationShortcuts: NSViewRepresentable {
    var enabled = true
    let move: (Int) -> Bool

    func makeNSView(context: Context) -> KeyView { KeyView() }

    func updateNSView(_ view: KeyView, context: Context) {
        view.move = enabled && context.environment.isEnabled ? move : nil
    }

    final class KeyView: NSView {
        var move: ((Int) -> Bool)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard let move, event.type == .keyDown, !isHiddenOrHasHiddenAncestor,
                  let window, event.window === window, window.attachedSheet == nil,
                  (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
                  event.charactersIgnoringModifiers?.lowercased() == "g" else { return false }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
            if modifiers == .command { return move(1) }
            if modifiers == [.command, .shift] { return move(-1) }
            return false
        }
    }
}
