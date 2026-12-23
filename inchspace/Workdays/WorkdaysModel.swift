import SwiftUI

/// The current month is local. Once entered, dates are calendar days without a time zone.
@MainActor @Observable final class WorkdaysModel {
    typealias Calculation = @Sendable (String, String, Bool, Bool, Set<Int>, String, String) async throws -> WorkdayCalculator.Result
    typealias ProjectionCalculation = @Sendable (String, WorkdayCalculator.Direction, String, Bool, Set<Int>, String, String) async throws -> WorkdayCalculator.Projection

    enum Mode: String, CaseIterable {
        case range = "统计区间", projection = "推算日期"
    }

    private enum Outcome {
        case range(WorkdayCalculator.Result)
        case projection(WorkdayCalculator.Projection)
    }

    struct Feedback: Identifiable {
        let id = UUID()
        let success: Bool
    }

    private static let names = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
    private let calculation: Calculation
    private let project: ProjectionCalculation
    private var work: Task<Void, Never>?
    private var outcome: Outcome?
    private var hasProjectionDraft = false
    var mode: Mode = .range {
        didSet {
            guard oldValue != mode else { return }
            leave()
            // Seed once, even when the user subsequently clears the base field.
            if mode == .projection, !hasProjectionDraft {
                base = start
                hasProjectionDraft = true
            }
        }
    }
    private(set) var start: String
    private(set) var end: String
    private(set) var base: String
    private(set) var count = "1"
    var direction: WorkdayCalculator.Direction = .forward { didSet { if oldValue != direction { invalidate() } } }
    var includeBase = false { didSet { if oldValue != includeBase { invalidate() } } }
    private(set) var extraRest = ""
    private(set) var extraWork = ""
    private(set) var restWeekdays: Set<Int> = [6, 7]
    var includeStart = true { didSet { if oldValue != includeStart { invalidate() } } }
    var includeEnd = true { didSet { if oldValue != includeEnd { invalidate() } } }
    var output: WorkdayCalculator.Result? {
        if case .range(let result) = outcome { result } else { nil }
    }
    var projection: WorkdayCalculator.Projection? {
        if case .projection(let result) = outcome { result } else { nil }
    }
    var hasResult: Bool { outcome != nil }
    var targetWeekday: String? {
        guard let day = projection?.weekday, (1...7).contains(day) else { return nil }
        return Self.names[day - 1]
    }
    private(set) var error: String?
    private(set) var feedback: Feedback?
    private(set) var editorID = UUID()
    private(set) var revision = UUID()

    convenience init(now: Date = .now, zone: TimeZone = .current, calculation: @escaping Calculation = {
        try await WorkdayCalculator.calculate(start: $0, end: $1, includeStart: $2, includeEnd: $3,
                                              restWeekdays: $4, extraRest: $5, extraWork: $6)
    }) {
        self.init(now: now, zone: zone, projection: {
            try await WorkdayCalculator.project(base: $0, direction: $1, count: $2, includeBase: $3,
                                                restWeekdays: $4, extraRest: $5, extraWork: $6)
        }, calculation: calculation)
    }

    init(now: Date, zone: TimeZone, projection: @escaping ProjectionCalculation, calculation: @escaping Calculation) {
        self.calculation = calculation
        project = projection
        let month = Self.month(containing: now, in: zone)
        (start, end) = month
        base = month.0
    }

    isolated deinit { work?.cancel() }

    var processing: Bool { work != nil }
    var reversed: Bool { mode == .range && WorkdayCalculator.isReversed(start: start, end: end) }
    var canCalculate: Bool {
        guard !processing else { return false }
        switch mode {
        case .range: return !start.isEmpty && !end.isEmpty && !reversed
        case .projection: return !base.isEmpty && !count.isEmpty
        }
    }

    private static func month(containing date: Date, in zone: TimeZone) -> (String, String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month], from: date)
        guard let year = parts.year, let month = parts.month,
              let days = calendar.range(of: .day, in: .month, for: date) else { return ("", "") }
        let prefix = String(format: "%04d-%02d-", year, month)
        return (prefix + "01", prefix + String(days.upperBound - 1))
    }

    var startBinding: Binding<String> { binding(\.start) }
    var endBinding: Binding<String> { binding(\.end) }
    var baseBinding: Binding<String> { binding(\.base) }
    var countBinding: Binding<String> { binding(\.count) }
    var extraRestBinding: Binding<String> { binding(\.extraRest, column: .extraRest) }
    var extraWorkBinding: Binding<String> { binding(\.extraWork, column: .extraWork) }

    private func binding(_ key: ReferenceWritableKeyPath<WorkdaysModel, String>,
                         column: WorkdayCalculator.Column? = nil) -> Binding<String> {
        let id = editorID
        return Binding(get: { self[keyPath: key] }, set: { value in
            guard self.editorID == id, !value.utf8.elementsEqual(self[keyPath: key].utf8) else { return }
            self.invalidate()
            guard value.utf8.count <= (column == nil ? 256 : WorkdayCalculator.byteLimit) else {
                // Recreate the native editor so an excessive paste cannot leave a truncated draft.
                self.editorID = UUID()
                let reason = column.map { "“\($0.rawValue)”超过 64 KiB" } ?? (key == \.count ? "工作日数输入过长" : "日期输入过长")
                self.error = "\(reason)，已保留修改前的内容。"
                return
            }
            self[keyPath: key] = value
        })
    }

    func toggleRest(_ weekday: Int) {
        guard (1...7).contains(weekday) else { return }
        invalidate()
        restWeekdays.formSymmetricDifference([weekday])
    }

    func swapDates() {
        guard mode == .range else { return }
        leave()
        (start, end) = (end, start)
    }

    func reset() { reset(now: .now, zone: .current) }

    func reset(now: Date, zone: TimeZone) {
        leave()
        (start, end) = Self.month(containing: now, in: zone)
        base = start
        hasProjectionDraft = mode == .projection
        count = "1"
        direction = .forward
        includeBase = false
        includeStart = true
        includeEnd = true
        restWeekdays = [6, 7]
        extraRest = ""
        extraWork = ""
    }

    @discardableResult
    func calculate() -> Task<Void, Never>? {
        guard canCalculate else { return nil }
        invalidate()
        let token = revision
        let task = Task { [weak self, mode, calculation, project, start, end, includeStart, includeEnd,
                           base, direction, count, includeBase, restWeekdays, extraRest, extraWork] in
            defer { if self?.revision == token { self?.work = nil } }
            do {
                try Task.checkCancellation()
                let result: Outcome
                switch mode {
                case .range:
                    result = .range(try await calculation(start, end, includeStart, includeEnd, restWeekdays, extraRest, extraWork))
                case .projection:
                    result = .projection(try await project(base, direction, count, includeBase, restWeekdays, extraRest, extraWork))
                }
                guard !Task.isCancelled, self?.revision == token else { return }
                // The result replaces both exception editors. Retire their pending callbacks.
                self?.editorID = UUID()
                self?.outcome = result
            } catch {
                guard !Task.isCancelled, self?.revision == token, !(error is CancellationError) else { return }
                self?.error = (error as? WorkdayCalculator.Failure)?.errorDescription ?? "计算未完成，请检查输入后重试。"
            }
        }
        work = task
        return task
    }

    func copy(revision: UUID, to board: NSPasteboard) {
        guard revision == self.revision, let outcome else { return }
        let days = restWeekdays.sorted().map { Self.names[$0 - 1] }.joined(separator: "、")
        let output: WorkdayCalculator.Result
        var summary: [String]
        let totals: String
        switch outcome {
        case .range(let result):
            output = result
            summary = ["\(start)（\(includeStart ? "含" : "不含")）至 \(end)（\(includeEnd ? "含" : "不含")）"]
            totals = "自然日 \(output.totalDays) 天 · 工作日 \(output.workdays) 天 · 休息日 \(output.restDays) 天"
        case .projection(let result):
            guard let targetWeekday else { return }
            output = result.summary
            summary = [
                "基准日 \(base) · \(direction.rawValue)推算 · \(includeBase ? "基准日为工作日时计入" : "不计基准日")",
                "目标日期 \(result.target) \(targetWeekday) · 距基准日 \(result.elapsedDays) 天"
            ]
            totals = "累计工作日 \(output.workdays) 天 · 休息日 \(output.restDays) 天 · 共计入 \(output.totalDays) 天"
        }
        summary += [
            "每周休息日 · \(days.isEmpty ? "无" : days)",
            totals,
            "实际补班 \(output.addedWorkdays) 天 · 额外休息 \(output.addedRestDays) 天",
            "与原规则相同 \(output.unchangedCount) 天 · 范围外 \(output.outsideCount) 天 · 重复 \(output.duplicateCount) 行",
            "仅按自定义规则计算，未自动计入法定节假日。"
        ]
        board.clearContents()
        feedback = Feedback(success: board.setString(summary.joined(separator: "\n"), forType: .string))
    }

    func clearFeedback(_ id: UUID) {
        if feedback?.id == id { feedback = nil }
    }

    private func invalidate() {
        revision = UUID()
        work?.cancel()
        work = nil
        outcome = nil
        error = nil
        feedback = nil
    }

    func cancel() {
        if processing { invalidate() }
    }

    func leave() {
        invalidate()
        editorID = UUID()
    }
}
