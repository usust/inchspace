import AppKit
import SwiftUI
import XCTest
@testable import inchspace

/// Offscreen SwiftUI fixture shared by read-only review panels.
@MainActor
final class ReviewPanelTestHost {
    let window: NSWindow
    let view: NSView
    private let suite = "ReviewPanelTestHost.\(UUID())"

    init(_ panel: some View, width: CGFloat, height: CGFloat = 469) throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        view = NSHostingView(rootView: panel.environment(\.compactToolHeader, true)
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults))
        window = NSWindow(contentRect: .init(x: -20_000, y: -20_000, width: width, height: height),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = view
        window.alphaValue = 0
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
    }

    func close() {
        window.close()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func control<T: NSView>(_ type: T.Type, in parent: NSView? = nil) -> T? {
        let current = parent ?? view
        if let control = current as? T { return control }
        for subview in current.subviews {
            if let result = control(type, in: subview) { return result }
        }
        return nil
    }

    // SwiftUI's virtual elements don't all conform to NSAccessibilityProtocol.
    private func attribute(_ name: String, on node: NSObject) -> Any? {
        node.responds(to: NSSelectorFromString(name)) ? node.value(forKey: name) : nil
    }

    private func elements(_ node: NSObject, depth: Int = 0) -> [NSObject] {
        guard depth < 24 else { return [] }
        let children = attribute("accessibilityChildren", on: node) as? [NSObject] ?? []
        return [node] + children.flatMap { elements($0, depth: depth + 1) }
    }

    private func labels(_ node: NSObject) -> [String] {
        ["accessibilityTitle", "accessibilityLabel", "accessibilityValue", "accessibilityHelp"]
            .compactMap { attribute($0, on: node) as? String }
    }

    private var nodes: [NSObject] {
        var result = elements(view)
        // HostingScrollView omits the lazy stack from accessibilityChildren.
        // Hit-test its visible document and walk up to the stack's AX container.
        if let scroll = control(NSScrollView.self), let document = scroll.documentView,
           !(document is NSTableView) {
            let rect = document.visibleRect.intersection(document.bounds)
            guard !rect.isEmpty else { return result }
            let point = document.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            var node = view.accessibilityHitTest(window.convertPoint(toScreen: point)) as? NSObject
            for _ in 0..<8 {
                guard let current = node, current !== view, current !== scroll else { break }
                let parent = attribute("accessibilityParent", on: current) as? NSObject
                if parent === scroll { result += elements(current); break }
                node = parent
            }
        }
        return result
    }

    var text: String { nodes.flatMap { labels($0) }.joined(separator: " • ") }

    @discardableResult
    func waitFor(_ expected: String, file: StaticString = #filePath, line: UInt = #line) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(2)
        var value = text
        while !value.contains(expected), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
            view.layoutSubtreeIfNeeded()
            value = text
        }
        XCTAssertTrue(value.contains(expected), "Missing \(expected) in \(value)", file: file, line: line)
        return value
    }

    func button(_ title: String) -> NSObject? {
        nodes.first {
            attribute("accessibilityRole", on: $0) as? String == "AXButton" && labels($0).contains(title)
        }
    }

    func buttonEnabled(_ title: String) -> Bool? {
        guard let node = button(title) else { return nil }
        return attribute("isAccessibilityEnabled", on: node) as? Bool
    }

    func press(_ title: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let node = try XCTUnwrap(button(title), "Missing \(title) in \(text)", file: file, line: line)
        let press = NSSelectorFromString("accessibilityPerformPress")
        guard node.responds(to: press) else { return XCTFail("Cannot press \(title)", file: file, line: line) }
        _ = node.perform(press)
    }
}
