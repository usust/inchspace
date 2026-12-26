import AppKit
import Combine
import SwiftUI

/// The transport authenticates the peer for every packet. Screen access is a separate,
/// short-lived local decision, independent of the device's file sharing permissions.
@MainActor final class MacAssistController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = MacAssistController()
    typealias Exchange = @MainActor @Sendable (Data) async throws -> Data

    private var host: MacAssistSession?
    private var invites = [UUID: Date]()
    private var panel: NSPanel?
    private var watchdog: Task<Void, Never>?
    private let desktop = MacAssistDesktop()
    private let clipboard = MacAssistClipboard()
    private var viewer: MacAssistViewer?
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private override init() {
        super.init()
        let stop = #selector(suspend)
        for name in [NSApplication.willTerminateNotification, NSApplication.willHideNotification] {
            NotificationCenter.default.addObserver(self, selector: stop, name: name, object: nil)
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: stop, name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: stop, name: .init("com.apple.screenIsLocked"),
                                                            object: nil, suspensionBehavior: .deliverImmediately)
        NotificationCenter.default.addObserver(self, selector: #selector(stopHosting),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// Never let events posted by our own remote-control path act as local consent or clipboard clicks.
    static var localClick: Bool {
        guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type),
              let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) else { return false }
        return source != Int64(getpid())
    }

    func open(peer: MacCloudPeer, exchange: @escaping Exchange) {
        if let panel {
            panel.orderFrontRegardless()
            return
        }
        if let viewer, viewer.peer.id == peer.id, viewer.running {
            viewer.show()
            return
        }
        viewer?.close()
        let next = MacAssistViewer(peer: peer, exchange: exchange)
        viewer = next
        next.show()
    }

    func receive(_ data: Data, from peer: MacCloudPeer) async throws -> Data {
        guard data.count <= MacAssistRequest.maxSize else { throw MacAssistSession.rejected }
        let request = try PropertyListDecoder().decode(MacAssistRequest.self, from: data)
        let result = try await respond(to: request, from: peer)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded = try encoder.encode(result)
        guard encoded.count <= MacAssistReply.maxSize else { throw MacAssistSession.rejected }
        return encoded
    }

    private func respond(to request: MacAssistRequest, from peer: MacCloudPeer) async throws -> MacAssistReply {
        let closed = MacAssistReply(request, .closed)
        if request.kind == .invite {
            let now = Date()
            invites = invites.filter { now.timeIntervalSince($0.value) < 40 }
            guard invites[request.session] == nil, invites.count < 16 else { return closed }
            let candidate = try MacAssistSession(request, peerID: peer.id, now: now, uptime: uptime)
            invites[request.session] = now
            guard host == nil, viewer?.running != true else { return closed }
            let displays = MacAssistDesktop.displays
            guard !displays.isEmpty else { return closed }
            host = candidate
            presentInvitation(peer: peer, displays: displays, session: candidate.id)
            return MacAssistReply(request, .waiting)
        }
        guard var current = host, current.peerID == peer.id, current.id == request.session else { return closed }
        guard let panel, panel.isVisible, !panel.isMiniaturized, !NSApp.isHidden, !current.expired(at: uptime) else {
            stopHosting()
            return closed
        }
        try current.accept(request, peerID: peer.id, now: Date(), uptime: uptime)
        host = current
        switch request.kind {
        case .invite: return closed
        case .end:
            stopHosting()
            return closed
        case .poll:
            if let grant = current.grant { return MacAssistReply(request, .approved, grant: grant) }
            return MacAssistReply(request, .waiting)
        case .frame:
            guard let display = request.display, let token = current.grant?.token else { throw MacAssistSession.rejected }
            do {
                try Task.checkCancellation()
                if !request.controlling || current.lastFrame != display { desktop.release() }
                if request.controlling { try desktop.apply(request.events, display: display, panel: panel) }
                let frame = try await desktop.frame(display: display, quality: request.quality)
                // Revocation, sleep, window close and account changes may all occur during capture.
                guard var state = host, state.grant?.token == token else { return closed }
                try Task.checkCancellation()
                guard panel.isVisible, !NSApp.isHidden else { throw MacAssistSession.rejected }
                try state.finishFrame(request, uptime: uptime)
                host = state
                clipboard.receive(request.text)
                return MacAssistReply(request, .frame, image: frame, text: clipboard.take())
            } catch {
                if host?.grant?.token == token { stopHosting() }
                return closed
            }
        }
    }

    private func presentInvitation(peer: MacCloudPeer, displays: [MacAssistDisplay], session: UUID) {
        let window = NSPanel(contentRect: .init(x: 0, y: 0, width: 480, height: 330),
                             styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.level = .floating
        window.title = "寸空间 · 远程协助请求"
        window.delegate = self
        panel = window
        let prompt = MacAssistPrompt(peer: peer, displays: displays, deny: { [weak self] in
            if self?.host?.id == session { self?.stopHosting() }
        }, approve: { [weak self] mode, allowed in
            guard let self, self.host?.id == session, Self.localClick, displays == MacAssistDesktop.displays,
                  mode == .view || allowed == displays else { throw MacAssistSession.rejected }
            try MacAssistDesktop.authorize(mode)
            guard var state = self.host, state.id == session, self.panel?.isVisible == true,
                  displays == MacAssistDesktop.displays else { throw MacAssistSession.rejected }
            let grant = MacAssistGrant(mode: mode, displays: allowed, token: UUID())
            try state.approve(grant, uptime: self.uptime)
            self.host = state
            self.showStopPanel(peer: peer, grant: grant)
        })
        window.contentView = NSHostingView(rootView: prompt)
        window.center()
        NSApp.unhide(nil)
        window.orderFrontRegardless()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard let self, let host = self.host, host.id == session else { return }
                if host.expired(at: self.uptime) || self.panel?.isVisible != true || NSApp.isHidden {
                    self.stopHosting()
                    return
                }
                if self.uptime - host.lastSeen >= 1.5 { self.desktop.release() }
            }
        }
    }

    private func showStopPanel(peer: MacCloudPeer, grant: MacAssistGrant) {
        guard let panel else { return }
        panel.title = "寸空间 · 正在共享屏幕"
        panel.becomesKeyOnlyIfNeeded = true
        panel.resignKey()
        let bar = MacAssistSharingBar(peer: peer, grant: grant, clipboard: clipboard, stop: { [weak self] in self?.stopHosting() })
        let view = NSHostingView(rootView: bar)
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        if let frame = panel.screen?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - 8))
        }
        panel.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSPanel === panel { stopHosting() }
    }

    @objc private func stopHosting() {
        host = nil
        desktop.release()
        clipboard.clear()
        watchdog?.cancel()
        watchdog = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
    }

    @objc private func suspend() { stopAll() }

    func stopAll() {
        stopHosting()
        viewer?.close()
        viewer = nil
    }
}

private struct MacAssistPrompt: View {
    let peer: MacCloudPeer
    let displays: [MacAssistDisplay]
    let deny: () -> Void
    let approve: (MacAssistGrant.Mode, [MacAssistDisplay]) throws -> Void
    @State private var selected: UInt32?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AppIconTile(symbol: "rectangle.inset.filled.and.person.filled", size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(peer.name) 请求远程协助").font(.headline).lineLimit(2).truncationMode(.middle)
                    Text("设备标识 · \(peer.keys.shortID)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            Picker("共享范围", selection: Binding(get: { selected ?? displays[0].id }, set: { selected = $0 })) {
                ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                    Text("\(index + 1) · \(display.name)").tag(display.id)
                }
                if displays.count > 1 { Text("所有显示器").tag(UInt32(0)) }
            }
            Text("请先核对标识并关闭敏感内容。对方能看到选中屏幕上的窗口和通知。你可以随时从悬浮窗停止共享，最长 30 分钟。")
                .fixedSize(horizontal: false, vertical: true)
            Text("允许控制会让对方在整台 Mac 上使用键盘和鼠标。多屏控制需选择所有显示器。")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("拒绝", role: .cancel, action: deny)
                Spacer()
                Button("仅共享画面") { decide(.view) }
                Button("允许键鼠控制") { decide(.control) }.disabled(displays.count > 1 && selected != 0)
            }
        }.padding(20).frame(width: 480).fixedSize(horizontal: false, vertical: true)
    }

    private func decide(_ mode: MacAssistGrant.Mode) {
        let selection = selected ?? displays[0].id
        do { try approve(mode, displays.filter { selection == 0 || $0.id == selection }) }
        catch { self.error = error.localizedDescription }
    }
}

private struct MacAssistSharingBar: View {
    let peer: MacCloudPeer
    let grant: MacAssistGrant
    @ObservedObject var clipboard: MacAssistClipboard
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "record.circle.fill").foregroundStyle(.red)
                Text(grant.mode == .control ? "已允许键鼠控制" : "仅共享画面").font(.headline)
                Text(peer.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("停止共享", action: stop).buttonStyle(.borderedProminent).tint(.red)
            }
            MacAssistClipboardBar(clipboard: clipboard)
        }.padding(12).frame(width: 438).fixedSize(horizontal: false, vertical: true)
    }
}

struct MacAssistClipboardBar: View {
    @ObservedObject var clipboard: MacAssistClipboard

    var body: some View {
        HStack(spacing: 8) {
            Button("发送剪贴板文本", systemImage: "paperplane", action: clipboard.send)
                .help("仅本次发送本机剪贴板的纯文本，最多 32 KiB")
            Button("复制收到的文本", systemImage: "doc.on.doc", action: clipboard.copy)
                .disabled(clipboard.incoming == nil).help("将对方刚发来的文本复制到本机剪贴板")
            if let message = clipboard.message { Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(message) }
        }.controlSize(.small)
    }
}
