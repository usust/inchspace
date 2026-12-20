import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class PetMailBubbleTests: XCTestCase {
    func testPlacementKeepsTipOnPetAtBothScreenEdgesAndFlipsNearMenuBar() {
        let screen = CGRect(x: -1280, y: -280, width: 1280, height: 900)
        let size = CGSize(width: 308, height: 150)
        for x in [screen.minX, screen.midX, screen.maxX - 90] {
            for y in [screen.minY, screen.midY, screen.maxY - 84] {
                let pet = CGRect(x: x, y: y, width: 90, height: 84)
                let layout = PetMailBubble.placement(pet: pet, size: size, in: screen)
                XCTAssertTrue(screen.contains(layout.frame))
                XCTAssertEqual(layout.frame.minX + layout.tipX, pet.midX)
                XCTAssertEqual(layout.above, y != screen.maxY - 84)
                XCTAssertEqual(layout.above ? layout.frame.minY : layout.frame.maxY,
                               layout.above ? pet.maxY : pet.minY)
            }
        }
    }

    func testBubbleAcceptsClicksWithoutFocusFollowsPetAndClearsOnDismiss() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No window server")
        let suite = "PetMailBubbleTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pet = DesktopPetPanel(defaults: defaults, onTap: {}, onHide: {}, onSettings: {})
        pet.update(content: Color.clear, size: CGSize(width: 120, height: 112), toolTip: "宠物")
        let bubble = PetMailBubble(pet: pet)
        defer { bubble.dismiss(); pet.close() }
        let mail = PetMailMessage(id: 123, accountID: "mock", account: "iCloud", sender: "示例", subject: "这是示例")
        var actions = [PetMailAction]()
        pet.orderFrontRegardless()
        bubble.show(mail) { actions.append($0) }
        let host = try XCTUnwrap(bubble.contentView)
        host.layoutSubtreeIfNeeded()
        bubble.displayIfNeeded()
        XCTAssertTrue(bubble.parent === pet)
        XCTAssertTrue(host.acceptsFirstMouse(for: nil))
        XCTAssertTrue(bubble.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(bubble.canBecomeKey)
        XCTAssertFalse(bubble.canBecomeMain)
        XCTAssertEqual(bubble.frame.minY, pet.frame.maxY)
        XCTAssertGreaterThan(bubble.frame.height, 100)

        // Exercise the actual SwiftUI buttons through the panel, without activating another app.
        for x in [CGFloat(45), 109, bubble.frame.width - 40] {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 38),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bubble.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                bubble.sendEvent(event)
            }
        }
        XCTAssertEqual(actions, [.dismiss, .read, .trash])

        let screen = try XCTUnwrap(pet.screen).visibleFrame
        pet.setFrameOrigin(CGPoint(x: screen.minX, y: screen.maxY - pet.frame.height))
        XCTAssertEqual(bubble.frame.maxY, pet.frame.minY)
        XCTAssertTrue(screen.contains(bubble.frame))
        let originalHeight = bubble.frame.height
        bubble.showError("邮件已移走。")
        XCTAssertFalse(bubble.contentView === host)
        XCTAssertLessThan(bubble.frame.height, originalHeight)
        bubble.dismiss()
        XCTAssertFalse(bubble.isVisible)
        XCTAssertNil(bubble.parent)
        XCTAssertNil(bubble.contentView)
        bubble.show(mail) { _ in XCTFail("Showing the same notice again must not perform an action") }
        XCTAssertTrue(bubble.parent === pet)
        XCTAssertEqual(bubble.frame.height, originalHeight)
        XCTAssertEqual(bubble.frame.maxY, pet.frame.minY)
    }
}
