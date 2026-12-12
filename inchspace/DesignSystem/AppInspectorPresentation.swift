import SwiftUI

private struct InspectorBackdrop: NSViewRepresentable {
    let dismiss: () -> Void

    final class BackdropView: NSView {
        var dismiss: (() -> Void)?
        private var beganInside = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.08).setFill()
            dirtyRect.fill()
        }

        override func mouseDown(with event: NSEvent) {
            beganInside = bounds.contains(convert(event.locationInWindow, from: nil))
        }

        override func mouseUp(with event: NSEvent) {
            let shouldDismiss = beganInside && bounds.contains(convert(event.locationInWindow, from: nil))
            beganInside = false
            if shouldDismiss { dismiss?() }
        }
    }

    func makeNSView(context: Context) -> BackdropView {
        let view = BackdropView()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: BackdropView, context: Context) { view.dismiss = dismiss }
}

/// Constrain the inspector to the active detail column. Changing pages or
/// selections must not resize the window's outer navigation split view.
private struct AppInspectorModifier<Panel: View>: ViewModifier {
    @Binding var isPresented: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var closeFocused: Bool
    @State private var previousResponder: NSView?
    let selectionKey: AnyHashable?
    let storageKey: String
    let width: CGFloat
    let minLeading: CGFloat
    let presentsInCompactWidth: Bool
    @ViewBuilder let panel: () -> Panel

    init(isPresented: Binding<Bool>, storageKey: String, selectionKey: AnyHashable?, width: CGFloat, minLeading: CGFloat, presentsInCompactWidth: Bool, @ViewBuilder panel: @escaping () -> Panel) {
        _isPresented = isPresented
        self.selectionKey = selectionKey
        self.storageKey = storageKey
        self.width = width
        self.minLeading = minLeading
        self.presentsInCompactWidth = presentsInCompactWidth
        self.panel = panel
    }

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < AppTokens.inspectorBreakpoint
            let showsPanel = isPresented && presentsInCompactWidth
            let overlaysContent = compact && showsPanel
            AppSplit(storageKey: storageKey, ideal: width, minLeading: minLeading, minTrailing: AppTokens.inspectorWidth,
                     savedColumn: .trailing, showsTrailing: isPresented && !compact) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(!overlaysContent)
                    .accessibilityHidden(overlaysContent)
            } trailing: { inspector(compact: false) }
            .overlay(alignment: .trailing) {
                if compact {
                    ZStack(alignment: .trailing) {
                        if showsPanel {
                            let panelWidth = min(width, geometry.size.width)
                            InspectorBackdrop(dismiss: close)
                                .frame(width: geometry.size.width - panelWidth, height: geometry.size.height)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityHidden(true).transition(.opacity)
                            let shape = UnevenRoundedRectangle(topLeadingRadius: AppTokens.radiusPanel, bottomLeadingRadius: AppTokens.radiusPanel)
                            inspector(compact: true)
                                .frame(width: panelWidth)
                                .clipShape(shape)
                                .overlay { shape.strokeBorder(.separator, lineWidth: contrast == .increased ? 1 : 0.5).allowsHitTesting(false) }
                                .shadow(color: .black.opacity(0.15), radius: 8, x: -2)
                                .focusSection()
                                .accessibilityAddTraits(.isModal)
                                .onExitCommand(perform: close)
                                .transition(reduceMotion ? .identity : .move(edge: .trailing))
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showsPanel)
                }
            }
            .onChange(of: overlaysContent, initial: true) { _, visible in
                if visible {
                    let responder = NSApp.keyWindow?.firstResponder as? NSView
                    if let editor = responder as? NSTextView, editor.isFieldEditor {
                        previousResponder = editor.delegate as? NSView
                    } else {
                        previousResponder = responder
                    }
                    closeFocused = true
                } else if let previousResponder {
                    self.previousResponder = nil
                    if let window = previousResponder.window, window.isKeyWindow { window.makeFirstResponder(previousResponder) }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
    }

    private func close() { isPresented = false }

    private func inspector(compact: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button("关闭检查器", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .focused($closeFocused)
                .keyboardShortcut(compact ? .cancelAction : nil)
                .help("关闭检查器").padding(AppTokens.inlineGap)
            ZStack {
                panel().id(selectionKey).transition(.opacity)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeOut(duration: 0.15), value: selectionKey)
        }
        .background(.background).clipped()
    }
}

extension View {
    func appInspector<Panel: View>(isPresented: Binding<Bool>, storageKey: String, selectionKey: AnyHashable? = nil, width: CGFloat = AppTokens.inspectorWidth, minLeading: CGFloat = 420,
                                   presentsInCompactWidth: Bool = true,
                                   @ViewBuilder content: @escaping () -> Panel) -> some View {
        modifier(AppInspectorModifier(isPresented: isPresented, storageKey: storageKey, selectionKey: selectionKey, width: width, minLeading: minLeading, presentsInCompactWidth: presentsInCompactWidth, panel: content))
    }
}
