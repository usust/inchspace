import AppKit
import SwiftUI

/// A fresh presentation shares the authorized CLI session, never a previous query or reveal.
@MainActor
final class BitwardenQuickPanel: NSObject, NSWindowDelegate {
    static let shared = BitwardenQuickPanel()
    private var panel: NSPanel?

    func close() { panel?.close() }

    func toggle() {
        if let sheet = panel?.attachedSheet {
            NSApp.activate(ignoringOtherApps: true)
            sheet.makeKeyAndOrderFront(nil)
            return
        }
        if let panel, panel.isVisible && panel.isKeyWindow {
            panel.close()
            return
        }
        guard NSApp.modalWindow == nil, !(NSApp.keyWindow is NSSavePanel) else { return }
        // A hidden panel can still own its SwiftUI view. Start a new presentation on
        // an explicit shortcut so a previous search cannot reappear on activation.
        close()
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "密码库快速查询"
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.isRestorable = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        self.panel = panel
        let view = BitwardenView(inSheet: true, store: .shared, closePanel: { [weak panel] in panel?.close() })
            .environment(\.compactToolHeader, true)
        panel.contentViewController = NSHostingController(rootView: view)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel else { return }
        if BitwardenStore.shared.window === panel { BitwardenStore.shared.clearTransientState() }
        self.panel = nil
    }
}
