import AppKit
import Carbon.HIToolbox
import Translation
import XCTest
@testable import inchspace

@MainActor
final class ScreenTranslationTests: XCTestCase {
    func testTranslationShortcutPersistsAndConflictsLeavePreviousValueIntact() throws {
        let suite = "translation-hotkeys-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = ScreenTranslationController(defaults: defaults)
        let original = TranslationShortcuts()
        XCTAssertEqual(controller.shortcuts, original)
        let new = AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_B), modifiers: UInt32(controlKey | optionKey), keyLabel: "B")
        XCTAssertNil(controller.setShortcut(new, for: .capture, global: .defaultShortcut))
        for conflict in [AppGlobalShortcut.defaultShortcut, original.selection,
                         AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(cmdKey | shiftKey), keyLabel: "L"),
                         AppGlobalShortcut(keyCode: UInt32(kVK_ANSI_X), modifiers: UInt32(shiftKey), keyLabel: "X")] {
            XCTAssertNotNil(controller.setShortcut(conflict, for: .capture, global: .defaultShortcut))
        }
        let reopened = ScreenTranslationController(defaults: defaults)
        XCTAssertEqual(reopened.shortcuts.capture, new)
        XCTAssertEqual(reopened.shortcuts.selection, original.selection)
        XCTAssertNotNil(reopened.setShortcut(new, for: .selection, global: .defaultShortcut))
    }

    func testScreenshotRecognizesEnglishAtItsOriginalPositionAndMatchesUnorderedTranslations() async throws {
        let size = NSSize(width: 720, height: 320)
        let fixture = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black]
            ("Open settings" as NSString).draw(at: CGPoint(x: 32, y: 235), withAttributes: attributes)
            ("Save changes" as NSString).draw(at: CGPoint(x: 32, y: 35), withAttributes: attributes)
            return true
        }
        let image = try XCTUnwrap(fixture.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let job = ScreenTranslationJob(image: image)
        await job.recognize()
        XCTAssertEqual(job.phase, .translating)
        XCTAssertEqual(job.blocks.map(\.source), ["Open settings", "Save changes"])
        let top = try XCTUnwrap(job.blocks.first?.bounds)
        let bottom = try XCTUnwrap(job.blocks.last?.bounds)
        XCTAssertLessThan(top.midY, 0.35)
        XCTAssertGreaterThan(bottom.midY, 0.7)

        let replies = zip(job.blocks, ["打开设置", "保存更改"]).map { block, chinese in
            TranslationSession.Response(sourceLanguage: .init(identifier: "en"), targetLanguage: .init(identifier: "zh-Hans"),
                                        sourceText: block.source, targetText: chinese, clientIdentifier: block.id.uuidString)
        }
        job.finish(Array(replies.dropLast()))
        guard case .failed = job.phase else { return XCTFail("Incomplete translations must be retriable") }
        XCTAssertTrue(job.translatedText.isEmpty)
        job.retry()
        XCTAssertNotNil(job.configuration)
        job.finish(replies.reversed())
        XCTAssertEqual(job.phase, .ready)
        XCTAssertEqual(job.translatedText, "打开设置\n\n保存更改")
    }

    func testTextSelectionPreservesParagraphsAndRejectsNonEnglishInput() {
        let job = ScreenTranslationJob(text: "  Open settings.\n\nSave your changes.\n")
        XCTAssertEqual(job.blocks.first?.source, "Open settings.\n\nSave your changes.")
        XCTAssertEqual(job.configuration?.target, Locale.Language(identifier: "zh-Hans"))
        for text in [" \n", "123", "中文"] {
            XCTAssertNil(ScreenTranslationJob(text: text).configuration)
        }
    }

    func testSystemServiceDeliversOnlyTheSelectionFromItsPasteboard() throws {
        let controller = ScreenTranslationController()
        let service = try XCTUnwrap((Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])?.first)
        let message = try XCTUnwrap(service["NSMessage"] as? String)
        XCTAssertTrue(controller.responds(to: NSSelectorFromString("\(message):userData:error:")))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        var error: NSString?
        controller.translateSelection(pasteboard, userData: nil, error: &error)
        XCTAssertNotNil(error)
        XCTAssertNil(controller.latest)
        error = nil
        pasteboard.setString("Read this selection", forType: .string)
        let existing = Set(NSApp.windows)
        defer { NSApp.windows.filter { !existing.contains($0) && $0 is NSPanel }.forEach { $0.close() } }
        controller.translateSelection(pasteboard, userData: nil, error: &error)
        XCTAssertNil(error)
        XCTAssertEqual(controller.latest?.blocks.first?.source, "Read this selection")
    }

    func testInstalledEnglishChineseTranslation() async throws {
        let source = Locale.Language(identifier: "en"), target = Locale.Language(identifier: "zh-Hans")
        guard await LanguageAvailability().status(from: source, to: target) == .installed else {
            throw XCTSkip("本机还未下载英译简体中文语言包。")
        }
        let job = ScreenTranslationJob(text: "Open settings")
        await job.translate(using: TranslationSession(installedSource: source, target: target))
        XCTAssertEqual(job.phase, .ready)
        XCTAssertNotNil(job.translatedText.range(of: "\\p{Han}", options: .regularExpression))
    }
}
