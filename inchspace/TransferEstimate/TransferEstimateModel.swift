import SwiftUI

@MainActor @Observable final class TransferEstimateModel {
    typealias Mode = TransferEstimateCalculator.Mode

    struct Feedback: Identifiable {
        let id = UUID()
        let success: Bool
    }

    var mode: Mode = .duration { didSet { if oldValue != mode { leave() } } }
    var sizeUnit: TransferEstimateCalculator.SizeUnit = .gb { didSet { if oldValue != sizeUnit { invalidate() } } }
    var speedUnit: TransferEstimateCalculator.SpeedUnit = .mbps { didSet { if oldValue != speedUnit { invalidate() } } }
    var targetUnit: TransferEstimateCalculator.SpeedUnit = .mbps { didSet { if oldValue != targetUnit { invalidate() } } }

    private(set) var size = ""
    private(set) var speed = ""
    private(set) var hours = ""
    private(set) var minutes = ""
    private(set) var seconds = ""
    private(set) var editorID = UUID()
    private(set) var revision = UUID()
    private(set) var output: TransferEstimateCalculator.Result?
    private(set) var error: String?
    private(set) var feedback: Feedback?

    var sizeBinding: Binding<String> { binding(\.size, .size) }
    var speedBinding: Binding<String> { binding(\.speed, .speed) }
    var hoursBinding: Binding<String> { binding(\.hours, .hours) }
    var minutesBinding: Binding<String> { binding(\.minutes, .minutes) }
    var secondsBinding: Binding<String> { binding(\.seconds, .seconds) }

    private func binding(_ key: ReferenceWritableKeyPath<TransferEstimateModel, String>,
                         _ field: TransferEstimateCalculator.Field) -> Binding<String> {
        let id = editorID
        return Binding(get: { self[keyPath: key] }, set: { value in
            guard self.editorID == id, !value.utf8.elementsEqual(self[keyPath: key].utf8) else { return }
            self.invalidate()
            let limit = TransferEstimateCalculator.inputByteLimit
            guard value.utf8.count <= limit else {
                // Restore the native editor as well as the draft. Never calculate a truncated paste.
                self.editorID = UUID()
                self.error = "“\(field.rawValue)”超过 \(limit) 字节，已保留修改前的内容。"
                return
            }
            self[keyPath: key] = value
        })
    }

    var canCalculate: Bool {
        // Empty time components count as zero. The calculator explains a zero total.
        !size.isEmpty && (mode == .rate || !speed.isEmpty)
    }

    func calculate() {
        guard canCalculate else { return }
        invalidate()
        do {
            output = try TransferEstimateCalculator.calculate(
                mode: mode, size: size, sizeUnit: sizeUnit, speed: speed, speedUnit: speedUnit,
                hours: hours, minutes: minutes, seconds: seconds, targetUnit: targetUnit
            )
        } catch {
            self.error = (error as? TransferEstimateCalculator.Failure)?.errorDescription ?? "计算未完成，请检查输入后重试。"
        }
    }

    func copy(revision: UUID, to board: NSPasteboard) {
        guard revision == self.revision, let output else { return }
        board.clearContents()
        feedback = Feedback(success: board.setString(output.summary, forType: .string))
    }

    func clearFeedback(_ id: UUID) {
        if feedback?.id == id { feedback = nil }
    }

    private func invalidate() {
        revision = UUID()
        output = nil
        error = nil
        feedback = nil
    }

    func leave() {
        invalidate()
        editorID = UUID()
    }

    func reset() {
        leave()
        size = ""
        speed = ""
        hours = ""
        minutes = ""
        seconds = ""
        sizeUnit = .gb
        speedUnit = .mbps
        targetUnit = .mbps
    }
}
