import AppKit
import SwiftUI

/// Closing the main window can leave the page mounted. End only its own file
/// session, and ignore close notifications from the file panel or other windows.
struct LocalFileWindow: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        NotificationCenter.default.addObserver(view, selector: #selector(Observer.close(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
        return view
    }

    func updateNSView(_ view: Observer, context: Context) { view.onClose = onClose }

    static func dismantleNSView(_ view: Observer, coordinator: ()) {
        view.onClose = nil
        NotificationCenter.default.removeObserver(view, name: NSWindow.willCloseNotification, object: nil)
    }

    final class Observer: NSView {
        var onClose: (() -> Void)?

        @objc func close(_ notification: Notification) {
            guard let window, (notification.object as? NSWindow) === window else { return }
            onClose?()
        }
    }
}
