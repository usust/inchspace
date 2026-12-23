import AppKit
import Carbon.HIToolbox
import SwiftUI

extension View {
    /// Let the search field and input method handle Escape when editing. A button's
    /// cancel shortcut can run before SwiftUI has observed a change of focus.
    func searchSheetEscape(perform action: @escaping () -> Void) -> some View {
        interactiveDismissDisabled()
            .background { SearchSheetEscape(escape: action).allowsHitTesting(false) }
            .onExitCommand(perform: action)
    }
}

struct SearchSheetEscape: NSViewRepresentable {
    let escape: () -> Void

    func makeNSView(context: Context) -> KeyView { KeyView() }

    func updateNSView(_ view: KeyView, context: Context) {
        view.escape = context.environment.isEnabled ? escape : nil
    }

    final class KeyView: NSView {
        var escape: (() -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            // AppKit can replay a modified Escape as an unmodified cancelOperation
            // key equivalent with a zero timestamp. Only handle the original key.
            guard let escape, event.type == .keyDown, event.timestamp > 0, event.keyCode == UInt16(kVK_Escape),
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty,
                  !isHiddenOrHasHiddenAncestor, let window, event.window === window,
                  NSApp.isActive, NSApp.keyWindow === window, window.attachedSheet == nil,
                  !(window.firstResponder is NSTextInputClient) else { return false }
            escape()
            return true
        }
    }
}
