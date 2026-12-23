import AppKit
import Observation
import UniformTypeIdentifiers

@MainActor @Observable final class QRCodeReaderModel {
    typealias Scanner = LocalFileSession<QRCodeScan>.Scanner

    private let session: LocalFileSession<QRCodeScan>
    private let pasteboard: NSPasteboard?
    @ObservationIgnored private var feedback: Task<Void, Never>?

    private var chosenID: Int?
    private(set) var isRevealed = false
    private(set) var copyMessage: String?

    init(scanner: @escaping Scanner = { try await QRCodeScanner.scan($0) }, pasteboard: NSPasteboard? = nil) {
        session = LocalFileSession(types: [.png, .jpeg, .heic], scanner: scanner) { error in
            (error as? QRCodeScanError)?.errorDescription ?? "无法识别图片，请重新选择。"
        }
        self.pasteboard = pasteboard
    }

    isolated deinit {
        feedback?.cancel()
    }

    var scan: QRCodeScan? { session.output }
    var selectedID: Int? { chosenID ?? scan?.codes.first?.id }
    var isChoosing: Bool { session.isChoosing }
    var isBusy: Bool { session.isBusy }
    var errorMessage: String? { session.errorMessage }
    var selected: QRCodeDetection? {
        guard let selectedID else { return nil }
        return scan?.codes.first { $0.id == selectedID }
    }
    var canCopy: Bool { !isChoosing && selected?.text?.isEmpty == false }

    func chooseImage() {
        session.choose(title: "选择一张包含二维码的图片", prompt: "识别", beforePresenting: hide) { [weak self] in
            self?.load($0)
        }
    }

    func load(_ url: URL) {
        chosenID = nil
        hide()
        session.load(url)
    }

    func clear() {
        session.clear()
        chosenID = nil
        hide()
    }

    func leave() { clear() }

    func select(_ id: Int) {
        guard !isChoosing, id != selectedID, scan?.codes.contains(where: { $0.id == id }) == true else { return }
        hide()
        chosenID = id
    }

    func toggleReveal() {
        guard canCopy else { return }
        isRevealed.toggle()
    }

    func hide() {
        isRevealed = false
        feedback?.cancel()
        feedback = nil
        copyMessage = nil
    }

    var displayText: String? {
        guard isRevealed, let text = selected?.text else { return nil }
        let blank = text.allSatisfy(\.isWhitespace)
        var output = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": output += "\\\\"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\n": output += blank ? "\\n" : "\n"
            default:
                let properties = scalar.properties
                if blank || properties.isBidiControl || properties.isDefaultIgnorableCodePoint ||
                    [.lineSeparator, .paragraphSeparator, .control, .format].contains(properties.generalCategory) {
                    output += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        return output
    }

    func copyText() {
        guard canCopy, let text = selected?.text else { return }
        feedback?.cancel()
        copyMessage = PrivateTextClipboard.write(text, to: pasteboard ?? .general) ? "已复制识别文字" : "复制失败，请重试。"
        feedback = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.copyMessage = nil
        }
    }
}
