import AppKit
import Carbon.HIToolbox
import Combine

/// All automatic clipboard switches share one reader and one change-count check.
@MainActor
final class PetClipboardMonitor: PetAlertMonitor {
    private static let sessions = NSMapTable<PetAlertSink, PetClipboardSession>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    private let kind: PetAlertKind
    private let session: PetClipboardSession
    private var running = false

    init(kind: PetAlertKind = .clipboard, sink: PetAlertSink) {
        self.kind = kind
        session = Self.sessions.object(forKey: sink) ?? PetClipboardSession(sink: sink)
        Self.sessions.setObject(session, forKey: sink)
    }

    func start() {
        guard !running, kind != .clipboard || PetClipboardType.allCases.contains(where: session.sink.allows) else { return }
        running = true
        session.attach(kind)
    }

    func stop() {
        guard running else { return }
        running = false
        // A combined bubble can include QR and image actions or both line and code actions.
        if kind == .qr || kind == .multiline { session.sink.pruneInvalid() }
        session.detach(kind)
    }

    isolated deinit { if running { session.detach(kind) } }

    func alert(for value: PetClipboardValue, change: Int) -> PetAlert {
        session.alert(for: value, change: change)
    }
}

@MainActor
final class PetClipboardSession {
    unowned let sink: PetAlertSink
    private var task: Task<Void, Never>?
    private var appChanges: AnyCancellable?
    private(set) var active = Set<PetAlertKind>()
    private var lastChange: Int?
    private var blocked = false
    private let pasteboard: NSPasteboard?
    var board: NSPasteboard { pasteboard ?? .general }

    init(sink: PetAlertSink, board: NSPasteboard? = nil) {
        self.sink = sink
        pasteboard = board
    }

    func attach(_ kind: PetAlertKind) {
        active.insert(kind)
        updateAccess()
        guard task == nil else { return }
        lastChange = board.changeCount
        appChanges = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didDeactivateApplicationNotification)
            .sink { [weak self] event in
                guard let self, let source = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      !PetClipboardReader.allows(source.bundleIdentifier ?? "", excluding: sink.excludedApps),
                      lastChange != board.changeCount else { return }
                lastChange = board.changeCount
                invalidate()
            }
        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                guard let self else { return }
                updateAccess()
                guard lastChange != board.changeCount else { continue }
                await check()
            }
        }
    }

    func detach(_ kind: PetAlertKind) {
        active.remove(kind)
        if kind == .clipboard { PetSpeech.stop() }
        guard active.isEmpty else { return }
        task?.cancel()
        task = nil
        appChanges = nil
        lastChange = nil
        blocked = false
    }

    private func invalidate() {
        for kind in active { sink.invalidate(kind) }
    }

    private func updateAccess() {
        let behavior = board.accessBehavior
        let unavailable = behavior == .alwaysDeny || behavior == .ask
        if unavailable && !blocked { invalidate() }
        blocked = unavailable
        for kind in active {
            sink.status(kind, blocked ? "请在系统设置的「从其他 App 粘贴」中允许寸空间读取剪贴板。" : nil)
        }
    }

    func check(manual: Bool = false) async {
        guard manual ? sink.isEnabled(.manual) : !active.isEmpty else { return }
        let change = board.changeCount
        lastChange = change
        invalidate()
        let textEnabled = manual || active.contains(.multiline) || active.contains(.code) ||
            active.contains(.clipboard) && PetClipboardType.allCases.contains { $0 != .image && sink.allows($0) }
        let imageEnabled = manual || active.contains(.qr) || active.contains(.clipboard) && sink.allows(.image)
        guard !sink.quiet, !blocked, pasteboard != nil || (!IsSecureEventInputEnabled() &&
                PetClipboardReader.allows(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "", excluding: sink.excludedApps)),
              manual || !PetAlertSink.isOwnCopy(board), let items = board.pasteboardItems, items.count == 1,
              let item = items.first, let input = PetClipboardReader.input(item, excluding: sink.excludedApps,
                  textEnabled: textEnabled, imageEnabled: imageEnabled) else {
            if manual { sink.post(PetAlert(kind: .manual, title: "没有可处理的内容", detail: "请检查剪贴板权限、来源和隐私标记。")) }
            return
        }
        let classification = await Task.detached(priority: .utility) { PetClipboardMatch.match(input) }.value
        guard !Task.isCancelled, isCurrent(change) else { return }
        let modes: Set<PetAlertKind> = manual ? [.manual] : active
        if let alert = makeAlert(classification, modes: modes, change: change) { sink.post(alert) }
        else if manual { sink.post(PetAlert(kind: .manual, title: "没有可处理的内容", detail: "敏感信息和不支持的格式会跳过。")) }
    }

    func isCurrent(_ change: Int) -> Bool {
        !blocked && lastChange == change && !sink.quiet && board.changeCount == change
    }

    func copy(_ text: String, change: Int, kind: PetAlertKind) {
        guard isCurrent(change), sink.isEnabled(kind) else { return }
        sink.copyObject(text as NSString, to: board)
    }

    func makeAlert(_ value: PetClipboardMatch?, modes: Set<PetAlertKind>, change: Int) -> PetAlert? {
        guard let value else { return nil }
        let manual = modes.contains(.manual)
        if let raw = value.raw, (value.code && (manual || modes.contains(.code))) ||
            (value.multiline && (manual || modes.contains(.multiline)) && value.standard?.type != .json) ||
            (manual && value.standard == nil) {
            let code = value.code && (manual || modes.contains(.code))
            let kind: PetAlertKind = manual ? .manual : (code ? .code : .multiline)
            return textNotice(raw, change: change, kind: kind, code: code,
                              lines: value.multiline && (manual || modes.contains(.multiline)))
        }
        guard let standard = value.standard else { return nil }
        let normal = manual || (modes.contains(.clipboard) && sink.allows(standard.type))
        let qr = standard == .image && (manual || modes.contains(.qr))
        guard normal || qr else { return nil }
        return alert(for: standard, change: change, kind: manual ? .manual : (normal ? .clipboard : .qr), qr: qr)
    }
}

nonisolated struct PetClipboardMatch: Sendable {
    let standard: PetClipboardValue?
    let raw: String?
    let code: Bool
    let multiline: Bool

    static func match(_ input: PetClipboardReader.Input) -> Self? {
        switch input {
        case .image: return Self(standard: .image, raw: nil, code: false, multiline: false)
        case .text(let raw):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, raw.utf8.count <= PetClipboardValue.textLimit, !PetClipboardValue.isSensitive(raw) else { return nil }
            let standard = PetClipboardValue.recognize(raw)
            return Self(standard: standard, raw: raw, code: standard == nil && PetTextTools.looksLikeCode(text),
                        multiline: text.contains(where: \.isNewline))
        }
    }
}
