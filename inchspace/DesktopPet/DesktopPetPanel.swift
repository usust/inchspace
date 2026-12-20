import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class DesktopPetPanel: NSPanel {
    private static let positionKey = "desktopPet.bottomCenter"
    private let defaults: UserDefaults
    private let host = NSHostingView(rootView: AnyView(EmptyView()))
    private let surface = PetSurface()
    private let onHide: () -> Void
    private let onSettings: () -> Void

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(defaults: UserDefaults, onTap: @escaping () -> Void, onHide: @escaping () -> Void,
         onSettings: @escaping () -> Void) {
        self.defaults = defaults
        self.onHide = onHide
        self.onSettings = onSettings
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "桌面宠物"
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        hidesOnDeactivate = false
        canHide = false
        allowsToolTipsWhenApplicationIsInactive = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false

        contentView = surface
        host.sizingOptions = []
        host.frame = surface.bounds
        host.autoresizingMask = [.width, .height]
        surface.addSubview(host)
        surface.onTap = onTap
        surface.onInteraction = { [weak self] in self?.stopStroll() }
        surface.didDrag = { [weak self] in self?.finishDrag() }

        let menu = NSMenu()
        let open = "打开桌面宠物设置…", hide = "收起桌面宠物"
        menu.addItem(withTitle: open, action: #selector(showSettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: hide, action: #selector(hidePet), keyEquivalent: "").target = self
        surface.menu = menu
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.button)
        surface.setAccessibilityLabel(title)
        surface.setAccessibilityHelp("单击互动，拖动调整位置，右键打开菜单。")
        surface.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: open) { onSettings(); return true },
            NSAccessibilityCustomAction(name: hide) { onHide(); return true }
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func update(content: some View, size: CGSize, toolTip: String) {
        host.rootView = AnyView(content.accessibilityHidden(true))
        surface.toolTip = toolTip
        surface.setAccessibilityValue(toolTip)
        if size != frame.size { restorePosition(size: size) }
    }

    var underPointer: Bool { surface.underPointer || surface.dragging || surface.grabPoint != nil }
    private var movement: Task<Void, Never>?
    private var stroll: (link: CADisplayLink, path: Stroll, started: CFTimeInterval, expectedFrame: CGRect)?
    var isStrolling: Bool { stroll != nil }
    var isResting = false {
        didSet { if isResting { stopStroll() } }
    }
    private var walk = false
    private var dock = false
    private var follow = false
    var shouldMove: () -> Bool = { true }

    func configure(menu: @escaping () -> NSMenu?, tap: @escaping (Int, CGPoint) -> Void,
                   hover: @escaping (Bool) -> Void) {
        surface.liveMenu = menu
        surface.click = tap
        surface.hover = hover
    }

    func updateBehavior(sink: PetAlertSink) {
        surface.canMove = sink.options.drag
        let canDrop = sink.acceptsDrops
        if canDrop && surface.drop == nil {
            surface.registerForDraggedTypes([.fileURL, .URL, .string] + PetClipboardReader.imageTypes)
            surface.drop = { [weak sink] board in
                guard let sink else { return false }
                return PetDropHandler.accept(board, sink: sink)
            }
        } else if !canDrop && surface.drop != nil {
            surface.unregisterDraggedTypes()
            surface.drop = nil
        }
        let canWalk = sink.isEnabled(.walk)
        let canDock = sink.isEnabled(.dock)
        let canFollow = canDock && sink.options.dockToWindow
        guard walk != canWalk || dock != canDock || follow != canFollow else { return }
        movement?.cancel()
        movement = nil
        walk = canWalk
        dock = canDock
        follow = canFollow
        restorePosition(size: frame.size)
        guard walk || follow else { return }
        movement = Task { [weak self] in
            var nextWalk = ContinuousClock.now + .seconds(15)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(canFollow ? 2 : 5)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                guard !self.isStrolling, self.canMoveNow else { continue }
                if canFollow, let window = PetWindowEdge.front() { self.perch(on: window) }
                else if canWalk && !self.isResting && ContinuousClock.now >= nextWalk {
                    self.startStroll()
                    let duration = self.isStrolling ? Stroll.duration : 0
                    nextWalk = .now + .seconds(duration + Double.random(in: 45...100))
                }
            }
        }
    }

    private var canMoveNow: Bool { isVisible && !underPointer && shouldMove() && !frame.contains(NSEvent.mouseLocation) }

    override func orderOut(_ sender: Any?) {
        stopStroll()
        super.orderOut(sender)
    }

    override func close() {
        movement?.cancel()
        movement = nil
        stopStroll()
        super.close()
    }

    static func snapped(_ frame: CGRect, in area: CGRect) -> CGPoint {
        let options = [CGPoint(x: area.minX, y: frame.minY), CGPoint(x: area.maxX - frame.width, y: frame.minY),
                       CGPoint(x: frame.minX, y: area.minY), CGPoint(x: frame.minX, y: area.maxY - frame.height)]
        func distance(_ point: CGPoint) -> CGFloat { hypot(point.x - frame.minX, point.y - frame.minY) }
        return options.min { distance($0) < distance($1) } ?? frame.origin
    }

    private func snap() {
        guard let area = screen?.visibleFrame else { return }
        setFrameOrigin(Self.snapped(frame, in: area))
    }

    private func perch(on window: CGRect) {
        guard let area = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: window.midX, y: window.midY)) })?.visibleFrame else { return }
        let x = window.maxX + frame.width < area.maxX ? window.maxX : window.minX - frame.width
        let origin = CGPoint(x: min(area.maxX - frame.width, max(area.minX, x)), y: min(area.maxY - frame.height, max(area.minY, window.minY)))
        if frame.origin != origin { setFrameOrigin(origin) }
    }

    struct Stroll {
        static let duration: TimeInterval = 2.4
        private let start: CGPoint
        private let delta: CGFloat
        private let lift: CGFloat

        init?(frame: CGRect, in area: CGRect, distance: CGFloat) {
            guard area.contains(frame), frame.minY - area.minY < max(36, frame.height / 2) else { return nil }
            let left = frame.midX > area.midX
            let room = left ? frame.minX - area.minX : area.maxX - frame.maxX
            let length = min(room, area.width / 4, distance).rounded(.down)
            guard length > 0 else { return nil }
            start = frame.origin
            delta = left ? -length : length
            lift = min(3, area.maxY - frame.maxY).rounded(.down)
        }

        func origin(at elapsed: TimeInterval) -> CGPoint {
            let t = min(1, max(0, elapsed / Self.duration))
            let step = sin(t * .pi * 8)
            // AppKit positions the panel in whole points. Only move it when the rounded position changes.
            return CGPoint(x: start.x + (delta * (0.5 - 0.5 * cos(t * .pi))).rounded(),
                           y: start.y + (lift * step * step).rounded())
        }
    }

    func startStroll() {
        guard !isStrolling, !isResting, canMoveNow, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let area = screen?.visibleFrame,
              let path = Stroll(frame: frame, in: area, distance: .random(in: 60...140)) else { return }
        let link = displayLink(target: self, selector: #selector(advanceStroll(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        stroll = (link, path, CACurrentMediaTime(), frame)
        link.add(to: .main, forMode: .common)
    }

    @objc private func advanceStroll(_ link: CADisplayLink) {
        guard let stroll, stroll.link === link else { return }
        guard frame == stroll.expectedFrame, canMoveNow, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stopStroll()
            return
        }
        // Both timestamps use the monotonic Core Animation clock. Skip missed frames after a busy main loop.
        let elapsed = link.targetTimestamp - stroll.started
        let origin = stroll.path.origin(at: elapsed)
        if origin != frame.origin {
            setFrameOrigin(origin)
            self.stroll?.expectedFrame = frame
        }
        if elapsed >= Stroll.duration { stopStroll() }
    }

    private func stopStroll() {
        stroll?.link.invalidate()
        stroll = nil
    }

    func resetPosition() {
        defaults.removeObject(forKey: Self.positionKey)
        restorePosition(size: frame.size)
    }

    @objc private func showSettings() { onSettings() }
    @objc private func hidePet() { onHide() }
    @objc private func screensChanged() { restorePosition(size: frame.size) }

    private func finishDrag() {
        let anchor = CGPoint(x: frame.midX, y: frame.minY)
        place(size: frame.size, bottomCenter: anchor)
        if dock { snap() }
        defaults.set([Double(frame.midX), Double(frame.minY)], forKey: Self.positionKey)
    }

    private func restorePosition(size: CGSize) {
        var anchor: CGPoint?
        if let values = defaults.array(forKey: Self.positionKey) as? [Double], values.count == 2,
           values.allSatisfy(\.isFinite) {
            anchor = CGPoint(x: values[0], y: values[1])
        }
        place(size: size, bottomCenter: anchor)
        if dock { snap() }
    }

    private func place(size: CGSize, bottomCenter: CGPoint?) {
        stopStroll()
        let screens = NSScreen.screens.map(\.visibleFrame)
        guard let rect = Self.placement(size: size, bottomCenter: bottomCenter, screens: screens) else { return }
        setFrame(rect, display: true)
    }

    /// Anchor the feet when resizing. Recover on the primary screen if a monitor was unplugged.
    static func placement(size: CGSize, bottomCenter: CGPoint?, screens: [CGRect]) -> CGRect? {
        guard let primary = screens.first else { return nil }
        var area = primary
        var origin = CGPoint(x: primary.maxX - size.width - 24, y: primary.minY + 24)
        if let anchor = bottomCenter {
            let proposed = CGRect(x: anchor.x - size.width / 2, y: anchor.y, width: size.width, height: size.height)
            let center = CGPoint(x: proposed.midX, y: proposed.midY)
            if let screen = screens.first(where: { $0.contains(center) }) ?? screens.first(where: { $0.intersects(proposed) }) {
                area = screen
                origin = proposed.origin
            }
        }
        origin.x = max(area.minX, min(origin.x, area.maxX - size.width))
        origin.y = max(area.minY, min(origin.y, area.maxY - size.height))
        return CGRect(origin: origin, size: size)
    }
}

private final class PetSurface: NSView {
    var onTap: () -> Void = {}
    var onInteraction: () -> Void = {}
    var didDrag: () -> Void = {}
    private(set) var grabPoint: CGPoint?
    private(set) var dragging = false
    var liveMenu: (() -> NSMenu?)?
    var click: ((Int, CGPoint) -> Void)?
    var hover: ((Bool) -> Void)?
    var drop: ((NSPasteboard) -> Bool)?
    var canMove = true
    private(set) var underPointer = false
    private var tracking: NSTrackingArea?

    override func menu(for event: NSEvent) -> NSMenu? {
        onInteraction()
        if let liveMenu { return liveMenu() }
        return super.menu(for: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { onInteraction(); underPointer = true; hover?(true) }
    override func mouseExited(with event: NSEvent) { underPointer = false; hover?(false) }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard drop != nil, sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        onInteraction()
        underPointer = true
        return .copy
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { underPointer = false }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { underPointer = false }
        return drop?(sender.draggingPasteboard) ?? false
    }

    // Keep the interaction target stable while SwiftUI redraws the sprite.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        onInteraction()
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        grabPoint = event.locationInWindow
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let grabPoint else { return }
        let point = event.locationInWindow
        guard dragging || hypot(point.x - grabPoint.x, point.y - grabPoint.y) >= 3 else { return }
        dragging = true
        guard canMove else { return }
        let mouse = window.convertPoint(toScreen: point)
        window.setFrameOrigin(CGPoint(x: mouse.x - grabPoint.x, y: mouse.y - grabPoint.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard grabPoint != nil else { return }
        grabPoint = nil
        defer { dragging = false }
        if dragging { if canMove { didDrag() } }
        else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            if let click { click(event.clickCount, event.locationInWindow) } else { onTap() }
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onInteraction()
        onTap()
        return true
    }
}

/// Opt-in accessibility lookup reads only the focused window's geometry.
private enum PetWindowEdge {
    static func front() -> CGRect? {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication, let primary = NSScreen.screens.first else { return nil }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let window = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.08)
        var position: CFTypeRef?, size: CFTypeRef?
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent),
              extent.width > 0, extent.height > 0 else { return nil }
        origin.y = primary.frame.maxY - origin.y - extent.height
        return CGRect(origin: origin, size: extent)
    }
}
