import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class DesktopPetPanelTests: XCTestCase {
    private let size = CGSize(width: 126, height: 105)
    private let primary = CGRect(x: 0, y: 50, width: 1280, height: 800)
    private let left = CGRect(x: -1024, y: -240, width: 1024, height: 768)

    func testPlacementRecoversOnPrimaryAfterDisconnectAndHandlesNoScreens() {
        let anchor = CGPoint(x: -480, y: 100)
        let original = DesktopPetPanel.placement(size: size, bottomCenter: anchor, screens: [primary, left])
        XCTAssertEqual(original, CGRect(x: -543, y: 100, width: 126, height: 105))
        let fallback = DesktopPetPanel.placement(size: size, bottomCenter: anchor, screens: [primary])
        XCTAssertEqual(fallback, CGRect(x: 1130, y: 74, width: 126, height: 105))
        XCTAssertNil(DesktopPetPanel.placement(size: size, bottomCenter: anchor, screens: []))
    }

    func testDropUsesScreenContainingCenterAndRespectsDockAndMenuBar() {
        let frames = [primary, left]
        let bottom = DesktopPetPanel.placement(size: size, bottomCenter: .init(x: -4, y: -260), screens: frames)
        XCTAssertEqual(bottom, CGRect(x: -126, y: -240, width: 126, height: 105))
        let seam = DesktopPetPanel.placement(size: size, bottomCenter: .init(x: -4, y: 100), screens: frames)
        XCTAssertEqual(seam?.minX, -126)
        let top = DesktopPetPanel.placement(size: size, bottomCenter: .init(x: 1250, y: 820), screens: frames)
        XCTAssertEqual(top?.maxX, primary.maxX)
        XCTAssertEqual(top?.maxY, primary.maxY)
    }

    func testStrollUsesElapsedTimeInEitherDirectionAndLandsAtTheStartingHeight() throws {
        for (x, delta) in [(CGFloat(-1000), CGFloat(120)), (-160, -120)] {
            let frame = CGRect(origin: CGPoint(x: x, y: left.minY + 24), size: size)
            let path = try XCTUnwrap(DesktopPetPanel.Stroll(frame: frame, in: left, distance: abs(delta)))
            XCTAssertEqual(path.origin(at: 0), frame.origin)
            XCTAssertEqual(path.origin(at: 0.15).y, frame.minY + 3)
            XCTAssertEqual(path.origin(at: 1.2), CGPoint(x: x + delta / 2, y: frame.minY))
            let end = CGPoint(x: x + delta, y: frame.minY)
            XCTAssertEqual(path.origin(at: 2.4), end)
            XCTAssertEqual(path.origin(at: 3), end)
            var previous = frame.minX
            for tick in 0...144 {
                let point = path.origin(at: Double(tick) / 60)
                XCTAssertGreaterThanOrEqual((point.x - previous) * delta, 0)
                XCTAssertLessThanOrEqual(abs(point.x - previous), 2)
                XCTAssertEqual(point.x, point.x.rounded())
                XCTAssertEqual(point.y, point.y.rounded())
                previous = point.x
            }
        }
    }

    func testStrollStaysInsideVisibleBoundsAndOnlyStartsAtTheBottom() throws {
        let area = CGRect(x: -190, y: -240, width: 150, height: 106)
        let frame = CGRect(origin: area.origin, size: size)
        let path = try XCTUnwrap(DesktopPetPanel.Stroll(frame: frame, in: area, distance: 140))
        for tick in 0...144 {
            let point = path.origin(at: Double(tick) / 60)
            XCTAssertTrue(area.contains(CGRect(origin: point, size: size)))
        }
        XCTAssertEqual(path.origin(at: 2.4).x, area.maxX - size.width)
        XCTAssertNil(DesktopPetPanel.Stroll(frame: frame, in: frame, distance: 140))
        let elevated = CGRect(origin: CGPoint(x: 20, y: primary.midY), size: size)
        XCTAssertNil(DesktopPetPanel.Stroll(frame: elevated, in: primary, distance: 140))
    }

    func testStrollCancelsOnResetResizeInteractionRestAndHide() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let suite = "DesktopPetPanelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let panel = DesktopPetPanel(defaults: defaults, onTap: {}, onHide: {}, onSettings: {})
        defer { panel.close() }
        panel.ignoresMouseEvents = true
        panel.update(content: Color.clear, size: size, toolTip: "")
        let area = try XCTUnwrap(panel.screen?.visibleFrame)
        let initial = panel.frame
        panel.orderFrontRegardless()
        func start() {
            let x = NSEvent.mouseLocation.x > area.midX ? area.minX : area.maxX - panel.frame.width
            panel.setFrameOrigin(CGPoint(x: x, y: area.minY))
            panel.startStroll()
            XCTAssertTrue(panel.isStrolling)
        }
        start()
        panel.resetPosition()
        XCTAssertFalse(panel.isStrolling)
        XCTAssertEqual(panel.frame, initial)
        start()
        panel.update(content: Color.clear, size: PetSize.small.dimensions, toolTip: "")
        XCTAssertFalse(panel.isStrolling)
        start()
        XCTAssertTrue(try XCTUnwrap(panel.contentView).accessibilityPerformPress())
        XCTAssertFalse(panel.isStrolling)
        start()
        panel.isResting = true
        XCTAssertFalse(panel.isStrolling)
        panel.startStroll()
        XCTAssertFalse(panel.isStrolling)
        panel.isResting = false
        start()
        panel.orderOut(nil)
        XCTAssertFalse(panel.isStrolling)
    }

    func testPanelReusesHostAndDistinguishesTappingFromDragging() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No window server")
        let suite = "DesktopPetPanelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var taps = 0, hides = 0, settings = 0
        let panel = DesktopPetPanel(defaults: defaults, onTap: { taps += 1 }, onHide: { hides += 1 },
                                    onSettings: { settings += 1 })
        defer { panel.close() }
        panel.update(content: Color.blue, size: size, toolTip: "耳机")
        let surface = try XCTUnwrap(panel.contentView)
        let host = try XCTUnwrap(surface.subviews.first)
        let initial = panel.frame
        panel.update(content: Color.orange, size: size, toolTip: "扬声器")
        XCTAssertTrue(host === surface.subviews.first)
        XCTAssertEqual(host.frame.size, size)
        XCTAssertEqual(surface.toolTip, "扬声器")
        XCTAssertEqual(surface.accessibilityValue() as? String, "扬声器")
        XCTAssertTrue(surface.accessibilityPerformPress())
        XCTAssertTrue(surface.acceptsFirstMouse(for: nil))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertFalse(panel.canHide)
        let menu = try XCTUnwrap(surface.menu)
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 1)
        XCTAssertEqual(settings, 1)
        XCTAssertEqual(hides, 1)

        func event(_ type: NSEvent.EventType, x: CGFloat = 60, y: CGFloat = 40) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                                            timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: 1))
        }
        surface.mouseDown(with: try event(.leftMouseDown))
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 61))
        surface.mouseUp(with: try event(.leftMouseUp))
        XCTAssertEqual(taps, 2)
        XCTAssertEqual(panel.frame, initial)

        surface.mouseDown(with: try event(.leftMouseDown))
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 10, y: 70))
        surface.mouseUp(with: try event(.leftMouseUp))
        XCTAssertEqual(taps, 2)
        XCTAssertEqual(panel.frame, initial.offsetBy(dx: -50, dy: 30))

        let restored = DesktopPetPanel(defaults: defaults, onTap: {}, onHide: {}, onSettings: {})
        defer { restored.close() }
        restored.update(content: Color.blue, size: size, toolTip: "耳机")
        XCTAssertEqual(restored.frame, panel.frame)
        restored.resetPosition()
        XCTAssertEqual(restored.frame, initial)
    }
}
