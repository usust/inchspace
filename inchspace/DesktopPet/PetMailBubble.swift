import AppKit
import SwiftUI

/// Only one non-activating bubble is attached to the pet, including when mail interrupts another alert.
@MainActor
final class PetMailBubble: NSPanel {
    private weak var pet: DesktopPetPanel?
    private var cardSize = CGSize.zero

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(pet: DesktopPetPanel) {
        self.pet = pet
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "桌面宠物提醒"
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        hidesOnDeactivate = false
        canHide = false
        allowsToolTipsWhenApplicationIsInactive = true
        level = pet.level
        collectionBehavior = pet.collectionBehavior
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true

        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
            center.addObserver(self, selector: #selector(reposition), name: name, object: pet)
        }
        center.addObserver(self, selector: #selector(reposition), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func show(_ message: PetMailMessage, onHover: @escaping (Bool) -> Void = { _ in }, onAction: @escaping (PetMailAction) -> Void) {
        present(.message(message, onAction), hover: onHover)
    }

    func show(_ summary: PetMailSummary, onHover: @escaping (Bool) -> Void, onAction: @escaping (PetMailAction) -> Void) {
        present(.summary(summary, onAction), hover: onHover)
    }

    func showIcon(_ symbol: String, hover: @escaping (Bool) -> Void, dismiss: @escaping () -> Void) {
        present(.hidden(symbol, dismiss), hover: hover)
    }

    func showError(_ text: String, onHover: @escaping (Bool) -> Void = { _ in }) { present(.error(text), hover: onHover) }

    func show(_ alert: PetAlert, sink: PetAlertSink) {
        if sink.options.privateMode {
            showIcon(alert.kind.symbol, hover: { sink.hover($0, id: alert.id) }) { sink.respond(to: alert.id) }
        } else { present(.alert(alert, sink), hover: { sink.hover($0, id: alert.id) }) }
        if isVisible { alert.onDisplay?() }
    }

    func dismiss() {
        orderOut(nil)
        parent?.removeChildWindow(self)
        contentView = nil
    }

    private func present(_ content: PetBubbleCard.Content, hover: @escaping (Bool) -> Void = { _ in }) {
        guard let pet else { return }
        let host = PetBubbleHost(rootView: PetBubbleCard(content: content, hover: hover))
        cardSize = host.intrinsicContentSize
        host.sizingOptions = []
        contentView = host
        reposition()
        if parent == nil { pet.addChildWindow(self, ordered: .above) }
        orderFrontRegardless()
    }

    @objc private func reposition() {
        guard let host = contentView as? PetBubbleHost, let pet,
              let screen = pet.screen ?? NSScreen.main else { return }
        let layout = Self.placement(pet: pet.frame, size: cardSize, in: screen.visibleFrame)
        if host.rootView.above != layout.above || host.rootView.tipX != layout.tipX {
            var card = host.rootView
            card.above = layout.above
            card.tipX = layout.tipX
            host.rootView = card
            invalidateShadow()
        }
        if frame != layout.frame { setFrame(layout.frame, display: true) }
    }

    /// AppKit measures from the bottom of the screen. Keep the tip over the pet even at the edges.
    static func placement(pet: CGRect, size: CGSize, in area: CGRect) -> (frame: CGRect, above: Bool, tipX: CGFloat) {
        let above = pet.maxY + size.height <= area.maxY || area.maxY - pet.maxY >= pet.minY - area.minY
        let margin = min(8, max(0, (area.width - size.width) / 2))
        let x = max(area.minX + margin, min(pet.midX - size.width / 2, area.maxX - size.width - margin))
        let y = max(area.minY, min(above ? pet.maxY : pet.minY - size.height, area.maxY - size.height))
        let tipX = max(32, min(pet.midX - x, size.width - 32))
        return (CGRect(origin: CGPoint(x: x, y: y), size: size), above, tipX)
    }
}

private final class PetBubbleHost: NSHostingView<PetBubbleCard> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct PetBubbleCard: View {
    enum Content {
        case message(PetMailMessage, (PetMailAction) -> Void)
        case summary(PetMailSummary, (PetMailAction) -> Void)
        case hidden(String, () -> Void)
        case error(String)
        case alert(PetAlert, PetAlertSink)
    }

    let content: Content
    var hover: (Bool) -> Void = { _ in }
    var above = true
    var tipX: CGFloat = 154
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = PetBubbleShape(above: above, tipX: tipX)
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            switch content {
            case .alert(let alert, let sink):
                PetAlertCard(alert: alert, sink: sink)
            case .hidden(let symbol, let close):
                HStack {
                    Image(systemName: symbol).font(.title2).foregroundStyle(Color.accentColor).accessibilityLabel("已隐藏内容")
                    Spacer()
                    Button("关闭", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            case .summary(let batch, let action):
                Label("收到 \(batch.count) 封新邮件", systemImage: "envelope.badge").font(.headline)
                Text(verbatim: batch.account).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: AppTokens.inlineGap) {
                    Button("知道了") { action(.dismiss) }
                    Button("打开邮件") { action(.read) }.buttonStyle(.borderedProminent)
                }.buttonStyle(.bordered)
            case .message(let mail, let action):
                HStack(spacing: AppTokens.inlineGap) {
                    Image(systemName: "envelope.fill").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    Text("新邮件").font(.callout.weight(.medium)).fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: mail.account).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: mail.sender).font(.headline).lineLimit(1)
                    Text(verbatim: mail.subject).lineLimit(2)
                }
                HStack(spacing: AppTokens.inlineGap) {
                    Button("知道了") { action(.dismiss) }.help("关闭提醒，保留未读状态")
                    Button("阅读") { action(.read) }.buttonStyle(.borderedProminent).help("在「邮件」中打开")
                    Spacer(minLength: 0)
                    Button("删除", role: .destructive) { action(.trash) }.help("移到废纸篓")
                }
                .buttonStyle(.bordered)
            case .error(let text):
                Label { Text(verbatim: text) } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        }
        .padding(AppTokens.cardPadding)
        .frame(width: width, alignment: .leading)
        .padding(above ? .bottom : .top, PetBubbleShape.depth)
        .background(reduceTransparency ? AnyShapeStyle(AppTokens.surfaceCard) : AnyShapeStyle(.regularMaterial), in: shape)
        .overlay { shape.stroke(AppTokens.separator, lineWidth: contrast == .increased ? 1 : 0.5).allowsHitTesting(false) }
        .fixedSize()
        .environment(\.appearsActive, true)
        .contentShape(Rectangle()).onHover(perform: hover)
        .onDisappear { hover(false) }
    }

    private var width: CGFloat {
        if case .hidden = content { return 104 }
        if case .alert = content { return 332 }
        return 308
    }
}

struct PetAlertCard: View {
    let alert: PetAlert
    let sink: PetAlertSink

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack(spacing: AppTokens.rowGap) {
                if let thumbnail = alert.thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFit()
                        .frame(width: 60, height: 50)
                        .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusControl))
                        .clipShape(.rect(cornerRadius: AppTokens.radiusControl)).accessibilityHidden(true)
                } else {
                    AppIconTile(symbol: alert.symbol, size: 36)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: alert.title).font(.headline).lineLimit(2)
                    if !alert.detail.isEmpty {
                        Text(verbatim: alert.detail).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle).help(alert.detail)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            ViewThatFits(in: .horizontal) {
                buttons(visible: 2).fixedSize(horizontal: true, vertical: false)
                buttons(visible: 1).fixedSize(horizontal: true, vertical: false)
                buttons(visible: 0)
            }
        }
    }

    private func buttons(visible: Int) -> some View {
        HStack(spacing: AppTokens.inlineGap) {
            Button("知道了") { sink.respond(to: alert.id) }
            ForEach(alert.actions.indices.prefix(visible), id: \.self) { index in
                if index == 0 && !alert.actions[index].destructive {
                    button(index).buttonStyle(.borderedProminent)
                } else { button(index) }
            }
            if alert.actions.count > visible {
                Menu {
                    ForEach(alert.actions.indices.dropFirst(visible), id: \.self) { index in
                        if alert.actions[index].destructive { Divider() }
                        button(index)
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden).fixedSize().accessibilityLabel("更多操作").help("更多操作")
            }
        }.buttonStyle(.bordered)
    }

    private func button(_ index: Int) -> some View {
        let action = alert.actions[index]
        return Button(action.title, role: action.destructive ? .destructive : nil) {
            sink.respond(to: alert.id, action: index)
        }
    }
}

private struct PetBubbleShape: Shape {
    static let depth: CGFloat = 10
    let above: Bool
    let tipX: CGFloat

    func path(in rect: CGRect) -> Path {
        let body = CGRect(x: rect.minX, y: above ? rect.minY : rect.minY + Self.depth,
                          width: rect.width, height: rect.height - Self.depth)
        let edge = above ? body.maxY : body.minY
        let tip = above ? rect.maxY - 1 : rect.minY + 1
        var tail = Path()
        tail.move(to: CGPoint(x: tipX - 12, y: edge))
        tail.addLine(to: CGPoint(x: tipX - 2, y: tip))
        tail.addQuadCurve(to: CGPoint(x: tipX + 2, y: tip), control: CGPoint(x: tipX, y: tip + (above ? 2 : -2)))
        tail.addLine(to: CGPoint(x: tipX + 12, y: edge))
        tail.closeSubpath()
        return Path(roundedRect: body, cornerRadius: AppTokens.radiusFloating).union(tail)
    }
}
