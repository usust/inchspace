import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

nonisolated enum MacAssistJPEG {
    static func encode(_ image: CGImage, quality: MacAssistQuality) throws -> Data {
        for compression in [quality.compression, 0.35] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: compression] as CFDictionary)
            if CGImageDestinationFinalize(destination), (1...MacAssistReply.maxImage).contains(data.length) { return data as Data }
        }
        throw MacLinkError("画面过大，请降低画质后重试。")
    }

    static func decode(_ data: Data) throws -> CGImage {
        let limit = MacAssistQuality.detailed.longSide
        guard (1...MacAssistReply.maxImage).contains(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...limit).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...limit).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height else { throw MacLinkError("对方的屏幕画面无效。") }
        return image
    }
}

/// Capture on demand. No background stream, audio, temporary files or global input monitor.
@MainActor final class MacAssistDesktop {
    private var keys = Set<UInt16>()
    private var buttons = Set<UInt16>()
    private var position = CGPoint.zero

    static var displays: [MacAssistDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber else { return nil }
            return MacAssistDisplay(id: number.uint32Value, name: screen.localizedName)
        }
    }

    static func authorize(_ mode: MacAssistGrant.Mode) throws {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw MacLinkError("请在系统设置的「隐私与安全性」中允许寸空间录制屏幕，然后重新同意。")
        }
        if mode == .control {
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            guard AXIsProcessTrustedWithOptions(prompt) else {
                throw MacLinkError("允许控制还需在系统设置中开启「辅助功能」。也可以仅共享画面。")
            }
        }
    }

    func frame(display: UInt32, quality: MacAssistQuality) async throws -> Data {
        guard CGDisplayIsActive(display) != 0, CGPreflightScreenCaptureAccess(), !IsSecureEventInputEnabled() else {
            throw MacAssistSession.rejected
        }
        let bounds = CGDisplayBounds(display)
        guard !bounds.isEmpty else { throw MacAssistSession.rejected }
        let size = quality.size(for: bounds.size)
        let configuration = SCScreenshotConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.showsCursor = true
        configuration.dynamicRange = .sdr
        let result = try await SCScreenshotManager.captureScreenshot(rect: bounds, configuration: configuration)
        guard let image = result.sdrImage, !IsSecureEventInputEnabled(), CGDisplayBounds(display) == bounds else {
            throw MacAssistSession.rejected
        }
        return try await Task.detached(priority: .userInitiated) { try MacAssistJPEG.encode(image, quality: quality) }.value
    }

    // Called only after the controller has checked the current local grant and stop panel.
    func apply(_ events: [MacAssistEvent], display: UInt32, panel: NSPanel) throws {
        guard !events.isEmpty else { return }
        let bounds = CGDisplayBounds(display)
        guard CGDisplayIsActive(display) != 0, !bounds.isEmpty, AXIsProcessTrusted(),
              CGPreflightScreenCaptureAccess(), !IsSecureEventInputEnabled() else { throw MacAssistSession.rejected }
        for input in events {
            guard input.valid, !IsSecureEventInputEnabled() else { throw MacAssistSession.rejected }
            let flags = CGEventFlags(rawValue: input.flags)
            switch input.kind {
            case .keyDown, .keyUp:
                guard !panel.isKeyWindow else { release(); continue }
                let down = input.kind == .keyDown
                if down { keys.insert(input.code) } else if keys.remove(input.code) == nil { continue }
                let event = CGEvent(keyboardEventSource: nil, virtualKey: input.code, keyDown: down)
                event?.flags = flags
                event?.post(tap: .cgSessionEventTap)
            case .down, .up, .move, .scroll:
                let point = input.point(in: bounds)
                // The consent and stop controls remain local even during remote control.
                let cocoaPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
                guard !panel.frame.insetBy(dx: -4, dy: -4).contains(cocoaPoint) else { release(); continue }
                position = point
                switch input.kind {
                case .move:
                    let type: CGEventType = buttons.contains(0) ? .leftMouseDragged : buttons.contains(1) ? .rightMouseDragged : .mouseMoved
                    mouse(type, button: buttons.contains(1) ? 1 : 0, flags: flags)
                case .down:
                    guard buttons.insert(input.code).inserted else { continue }
                    mouse(input.code == 0 ? .leftMouseDown : .rightMouseDown, button: input.code, flags: flags, clicks: input.clicks)
                case .up:
                    guard buttons.remove(input.code) != nil else { continue }
                    mouse(input.code == 0 ? .leftMouseUp : .rightMouseUp, button: input.code, flags: flags, clicks: input.clicks)
                case .scroll:
                    let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: input.dy, wheel2: input.dx, wheel3: 0)
                    event?.location = point
                    event?.flags = flags
                    event?.post(tap: .cgSessionEventTap)
                default: break
                }
            }
        }
    }

    private func mouse(_ type: CGEventType, button: UInt16, flags: CGEventFlags = [], clicks: Int = 1) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: button == 0 ? .left : .right)
        event?.flags = flags
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        event?.post(tap: .cgSessionEventTap)
    }

    func release() {
        for code in keys {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
            event?.flags = []
            event?.post(tap: .cgSessionEventTap)
        }
        keys.removeAll()
        for button in buttons { mouse(button == 0 ? .leftMouseUp : .rightMouseUp, button: button) }
        buttons.removeAll()
    }
}

@MainActor final class MacAssistClipboard: ObservableObject {
    @Published private(set) var incoming: String?
    @Published private(set) var message: String?
    private var outgoing: String?

    func send() {
        guard MacAssistController.localClick else { return }
        let board = NSPasteboard.general
        let change = board.changeCount
        let blocked = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        guard let types = board.types, !types.contains(where: { blocked.contains($0.rawValue) }),
              let value = board.string(forType: .string), (1...MacAssistRequest.maxText).contains(value.utf8.count),
              board.changeCount == change else {
            message = "只能发送 32 KiB 以内的普通文本。"
            return
        }
        outgoing = value
        message = "等待发送文本…"
    }

    func receive(_ text: String?) {
        guard let text, (1...MacAssistRequest.maxText).contains(text.utf8.count) else { return }
        incoming = text
        message = "收到 \(text.utf8.count) 字节文本"
    }

    func copy() {
        guard MacAssistController.localClick, let incoming else { return }
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(incoming, forType: .string) else { message = "无法复制文本"; return }
        self.incoming = nil
        message = "已复制到本机"
    }

    func take() -> String? {
        let text = outgoing
        outgoing = nil
        if text != nil { message = "已提交文本" }
        return text
    }

    func clear() {
        incoming = nil
        outgoing = nil
        message = nil
    }
}
