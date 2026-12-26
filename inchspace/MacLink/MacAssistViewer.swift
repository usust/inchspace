import AppKit
import Combine
import SwiftUI

/// Use end-to-end frame time, including capture and decode. Downshift quickly
/// on congestion and require a longer stable period before increasing detail.
nonisolated struct MacAssistAdaptiveQuality {
    private(set) var current = MacAssistQuality.balanced
    private var slow = 0
    private var fast = 0

    mutating func observe(_ elapsed: Duration) {
        slow = elapsed > .milliseconds(330) ? slow + 1 : 0
        fast = elapsed < .milliseconds(130) ? fast + 1 : 0
        if slow >= 3 {
            current = current == .detailed ? .balanced : .economy
            slow = 0
        } else if fast >= 18 {
            current = current == .economy ? .balanced : .detailed
            fast = 0
        }
    }
}

@MainActor final class MacAssistViewer: NSObject, ObservableObject, NSWindowDelegate {
    let peer: MacCloudPeer
    let clipboard = MacAssistClipboard()
    @Published private(set) var running = false
    @Published private(set) var message = "正在连接…"
    @Published private(set) var grant: MacAssistGrant?
    @Published private(set) var display: UInt32 = 0
    @Published private(set) var controlling = false
    @Published private(set) var image: CGImage?
    @Published var quality: MacAssistQuality?
    private var adaptive = MacAssistAdaptiveQuality()
    @Published var zoom = 1.0
    private let exchange: MacAssistController.Exchange
    private let session = UUID()
    private var sequence = 0
    private var window: NSWindow?
    private var operation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var events: [MacAssistEvent] = []
    private var mustRelease = false

    init(peer: MacCloudPeer, exchange: @escaping MacAssistController.Exchange) {
        self.peer = peer
        self.exchange = exchange
    }

    func show() {
        if let window { window.makeKeyAndOrderFront(nil); return }
        let next = NSWindow(contentRect: .init(x: 0, y: 0, width: 1060, height: 720),
                            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        next.isReleasedWhenClosed = false
        next.isRestorable = false
        next.title = "远程协助 · \(peer.name) · \(peer.keys.shortID)"
        next.collectionBehavior = [.fullScreenPrimary]
        next.acceptsMouseMovedEvents = true
        next.contentMinSize = CGSize(width: 820, height: 440)
        next.delegate = self
        window = next
        next.contentView = NSHostingView(rootView: MacAssistViewerView(model: self))
        next.center()
        NSApp.activate()
        next.makeKeyAndOrderFront(nil)
        start()
    }

    func start() {
        guard sequence == 0, !running else { return }
        running = true
        setTimeout(50, message: "对方没有在 50 秒内同意，请重新发起。")
        operation = Task { [weak self] in
            guard let self else { return }
            do { try await self.run() }
            catch {
                if !Task.isCancelled {
                    self.finish((error as? MacLinkError)?.message ?? "连接已中断，请确认两台 Mac 仍在线。")
                }
            }
        }
    }

    private func run() async throws {
        var kind = MacAssistRequest.Kind.invite
        while running {
            try Task.checkCancellation()
            let began = ContinuousClock.now
            sequence += 1
            var request = MacAssistRequest(kind: kind, session: session, sequence: sequence)
            if let grant {
                request.token = grant.token
                request.display = display
                request.quality = quality ?? adaptive.current
                request.controlling = controlling && !mustRelease
                if request.controlling { request.events = events }
                events.removeAll(keepingCapacity: true)
                mustRelease = false
                request.text = clipboard.take()
            }
            let data = try await exchange(PropertyListEncoder().encode(request))
            try Task.checkCancellation()
            guard data.count <= MacAssistReply.maxSize else { throw MacAssistSession.rejected }
            let reply = try PropertyListDecoder().decode(MacAssistReply.self, from: data)
            guard reply.matches(request) else { throw MacAssistSession.rejected }
            switch reply.status {
            case .waiting:
                kind = .poll
                message = "等待对方选择仅共享画面或允许键鼠控制…"
                try await Task.sleep(for: .milliseconds(700))
            case .approved:
                guard let approved = reply.grant, let first = approved.displays.first else { throw MacAssistSession.rejected }
                grant = approved
                display = first.id
                kind = .frame
                message = "正在接收屏幕画面…"
                setTimeout(8, message: "未能接收画面，协助已结束。")
            case .frame:
                guard let bytes = reply.image else { throw MacAssistSession.rejected }
                let decoded = try await Task.detached(priority: .userInitiated) { try MacAssistJPEG.decode(bytes) }.value
                try Task.checkCancellation()
                if request.display == display { image = decoded }
                if quality == nil { adaptive.observe(began.duration(to: .now)) }
                clipboard.receive(reply.text)
                setTimeout(8, message: "连接已中断，协助已结束。")
                // One outstanding request at most. A slower connection naturally lowers the rate.
                try await Task.sleep(until: began + .milliseconds(100), clock: .continuous)
            case .closed:
                finish(grant == nil ? "对方未接受请求或正在协助其他设备。" : "对方已停止共享或屏幕不可用。", notify: false)
                return
            }
        }
    }

    private func setTimeout(_ seconds: Int, message: String) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.finish(message)
        }
    }

    private func finish(_ reason: String, notify: Bool = true) {
        guard running else { return }
        running = false
        timeout?.cancel()
        timeout = nil
        operation?.cancel()
        operation = nil
        setControl(false)
        clipboard.clear()
        grant = nil
        image = nil
        message = reason
        if notify, sequence > 0 {
            let end = MacAssistRequest(kind: .end, session: session, sequence: sequence + 1)
            Task { [exchange] in _ = try? await exchange(PropertyListEncoder().encode(end)) }
        }
    }

    func close() {
        finish("协助已结束。")
        window?.close()
    }

    func toggleFullScreen() { window?.toggleFullScreen(nil) }
    func windowDidResignKey(_ notification: Notification) { setControl(false) }
    func windowWillMiniaturize(_ notification: Notification) { finish("窗口已最小化，协助已结束。") }
    func windowWillClose(_ notification: Notification) {
        finish("协助已结束。")
        window?.delegate = nil
        window?.contentView = nil
        window = nil
    }

    func selectDisplay(_ id: UInt32) {
        guard display != id, grant?.displays.contains(where: { $0.id == id }) == true else { return }
        setControl(false)
        image = nil
        display = id
    }

    func setControl(_ enabled: Bool) {
        if enabled {
            guard running, window?.isKeyWindow == true, NSApp.isActive, image != nil, grant?.mode == .control else { return }
        } else {
            events.removeAll()
            mustRelease = true
        }
        if controlling != enabled { controlling = enabled }
    }

    func enqueue(_ event: MacAssistEvent) {
        guard controlling, window?.isKeyWindow == true, NSApp.isActive, !mustRelease, event.valid else { return }
        if event.kind == .move, events.last?.kind == .move { events.removeLast() }
        guard events.count < MacAssistRequest.maxEvents else { setControl(false); return }
        events.append(event)
    }
}

private struct MacAssistViewerView: View {
    @ObservedObject var model: MacAssistViewer

    var body: some View {
        VStack(spacing: 0) {
            if let grant = model.grant {
                HStack(spacing: 12) {
                    Picker("显示器", selection: Binding(get: { model.display }, set: model.selectDisplay)) {
                        ForEach(Array(grant.displays.enumerated()), id: \.element.id) { index, display in
                            Text("\(index + 1) · \(display.name)").tag(display.id)
                        }
                    }.labelsHidden().frame(maxWidth: 210).help("切换已授权的显示器")
                    Picker("画质", selection: $model.quality) {
                        Text("自动").tag(nil as MacAssistQuality?)
                        ForEach(MacAssistQuality.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                    }.frame(width: 124)
                    Picker("缩放", selection: $model.zoom) {
                        Text("适应窗口").tag(1.0)
                        Text("125%").tag(1.25)
                        Text("150%").tag(1.5)
                        Text("200%").tag(2.0)
                    }.frame(width: 140)
                    Spacer(minLength: 0)
                    if grant.mode == .control {
                        Toggle("键鼠控制", isOn: Binding(get: { model.controlling }, set: model.setControl))
                            .toggleStyle(.switch).disabled(model.image == nil)
                    } else { Label("仅观看", systemImage: "eye") }
                    Button("切换全屏", systemImage: "arrow.up.left.and.arrow.down.right", action: model.toggleFullScreen)
                        .labelStyle(.iconOnly).help("切换全屏")
                    Button("结束协助", action: model.close).buttonStyle(.borderedProminent).tint(.red)
                }.padding(12)
                Divider()
            }
            if let image = model.image {
                GeometryReader { proxy in
                    ScrollView([.horizontal, .vertical]) {
                        MacAssistCanvas(model: model, image: image)
                            .frame(width: proxy.size.width * model.zoom, height: proxy.size.height * model.zoom)
                    }.background(Color.black)
                }
                Divider()
                HStack {
                    MacAssistClipboardBar(clipboard: model.clipboard)
                    Spacer(minLength: 0)
                    Text(model.controlling ? "点击画面操作 · Esc 暂停控制" : "\(image.width) × \(image.height)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(12)
            } else {
                VStack(spacing: 14) {
                    if model.running { ProgressView() } else { Image(systemName: "display").font(.system(size: 38)).foregroundStyle(.secondary) }
                    Text(model.peer.name).font(.title2.weight(.semibold)).lineLimit(2)
                    Text(model.message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if model.grant == nil { Button(model.running ? "取消请求" : "关闭", action: model.close) }
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(minWidth: 820, minHeight: 440)
    }
}

private struct MacAssistCanvas: NSViewRepresentable {
    let model: MacAssistViewer
    let image: CGImage
    func makeNSView(context: Context) -> MacAssistImageView { MacAssistImageView() }
    func updateNSView(_ view: MacAssistImageView, context: Context) {
        view.model = model
        view.image = image
        view.needsDisplay = true
    }
}

/// Input is scoped to the foreground canvas. No global monitors or background keystrokes.
final class MacAssistImageView: NSView {
    weak var model: MacAssistViewer?
    var image: CGImage?
    private var tracking: NSTrackingArea?
    override var acceptsFirstResponder: Bool { model?.controlling == true }

    static func imageRect(_ size: CGSize, in bounds: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    private var imageRect: CGRect {
        guard let image else { return .zero }
        return Self.imageRect(.init(width: image.width, height: image.height), in: bounds)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        if let image { NSGraphicsContext.current?.cgContext.draw(image, in: imageRect) }
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect], owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
        super.updateTrackingAreas()
    }

    override func resignFirstResponder() -> Bool {
        model?.setControl(false)
        return super.resignFirstResponder()
    }

    private var focused: Bool {
        window?.isKeyWindow == true && window?.firstResponder === self && NSApp.isActive && model?.controlling == true
    }

    private func flags(_ event: NSEvent) -> UInt64 { UInt64(event.modifierFlags.rawValue) & MacAssistEvent.allowedFlags }

    private func pointer(_ event: NSEvent, kind: MacAssistEvent.Kind, button: UInt16 = 0) {
        guard model?.controlling == true, window?.isKeyWindow == true else { return }
        let point = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard rect.contains(point) else {
            if kind == .up { model?.setControl(false) }
            return
        }
        if kind == .down { window?.makeFirstResponder(self) }
        guard focused else { return }
        var input = MacAssistEvent(kind: kind, x: (point.x - rect.minX) / rect.width,
                                   y: (rect.maxY - point.y) / rect.height, code: button, flags: flags(event))
        if kind == .down || kind == .up { input.clicks = min(max(1, event.clickCount), 3) }
        if kind == .scroll {
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            input.dx = Int32(min(1200, max(-1200, event.scrollingDeltaX * factor)))
            input.dy = Int32(min(1200, max(-1200, event.scrollingDeltaY * factor)))
        }
        model?.enqueue(input)
    }

    override func mouseDown(with event: NSEvent) { pointer(event, kind: .down) }
    override func mouseDragged(with event: NSEvent) { pointer(event, kind: .move) }
    override func mouseUp(with event: NSEvent) { pointer(event, kind: .up) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, kind: .down, button: 1) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event, kind: .move, button: 1) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, kind: .up, button: 1) }
    override func mouseMoved(with event: NSEvent) { pointer(event, kind: .move) }
    override func scrollWheel(with event: NSEvent) {
        if focused { pointer(event, kind: .scroll) } else { super.scrollWheel(with: event) }
    }

    override func keyDown(with event: NSEvent) {
        guard focused else { super.keyDown(with: event); return }
        if event.keyCode == 53 { model?.setControl(false); return }
        model?.enqueue(.init(kind: .keyDown, code: event.keyCode, flags: flags(event)))
    }
    override func keyUp(with event: NSEvent) {
        guard focused else { super.keyUp(with: event); return }
        model?.enqueue(.init(kind: .keyUp, code: event.keyCode, flags: flags(event)))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Forward standard editing shortcuts. Window and application shortcuts stay local.
        guard focused, event.type == .keyDown, event.modifierFlags.contains(.command),
              ["a", "c", "v", "x", "z", "f", "s"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "") else {
            return super.performKeyEquivalent(with: event)
        }
        model?.enqueue(.init(kind: .keyDown, code: event.keyCode, flags: flags(event)))
        model?.enqueue(.init(kind: .keyUp, code: event.keyCode, flags: flags(event)))
        return true
    }
}
