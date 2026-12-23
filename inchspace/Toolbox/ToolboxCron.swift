import SwiftUI

@MainActor @Observable final class ToolboxCron {
    typealias Zone = ToolboxSchedule.Zone
    typealias Occurrence = ToolboxSchedule.Occurrence
    typealias Engine = @Sendable (String, Date, TimeZone) async throws -> [Date]
    private typealias Clock = ToolboxSchedule.Clock

    struct Output: Identifiable {
        let id = UUID()
        let rule: String
        let zoneName: String
        let baseline: String
        let rows: [String]

        var limitNote: String? {
            guard rows.count < 10 else { return nil }
            return rows.isEmpty ? "截至 2099 年底没有匹配的触发时间。" : "截至 2099 年底仅有 \(rows.count) 次。"
        }

        var notice: String? {
            guard !rows.isEmpty else { return nil }
            var heading = ["Cron · \(rule)", "时区 · \(zoneName)", "基准 · \(baseline)", "基准之后的触发时间"]
            if let limitNote { heading.append(limitNote) }
            return (heading + rows).joined(separator: "\n")
        }
    }

    struct Feedback: Identifiable {
        let id = UUID()
        let success: Bool
    }

    let local: Zone
    private(set) var zone: Zone
    private(set) var expression = ""
    private(set) var day: String
    private(set) var time: String
    private(set) var occurrences: [Occurrence] = []
    private(set) var selected: Date?
    private(set) var output: Output?
    private(set) var error: String?
    private(set) var feedback: Feedback?
    private(set) var editorID = UUID()
    private(set) var revision = UUID()
    private let engine: Engine
    private var worker: Task<Void, Never>?
    var processing: Bool { worker != nil }

    init(now: Date = .now, local: TimeZone = .current, engine: @escaping Engine = {
        try await ToolboxCronEngine.preview($0, after: $1, in: $2)
    }) {
        let source = Zone(local)
        self.local = source
        self.zone = source
        self.engine = engine
        let clock = Self.clock(now, in: source)
        day = clock.day
        time = clock.time
        resolveBaseline()
    }

    isolated deinit { worker?.cancel() }

    var expressionBinding: Binding<String> { binding(\.expression) }
    var dayBinding: Binding<String> { binding(\.day) }
    var timeBinding: Binding<String> { binding(\.time) }

    private func binding(_ field: ReferenceWritableKeyPath<ToolboxCron, String>) -> Binding<String> {
        let id = editorID
        return Binding(get: { self[keyPath: field] }, set: { value in
            guard id == self.editorID, !value.utf8.elementsEqual(self[keyPath: field].utf8) else { return }
            self.invalidate()
            if value.utf8.count > 256 {
                // Keep neither a valid-looking prefix nor an old rule after a rejected paste.
                self.editorID = UUID()
                self[keyPath: field] = ""
                if field != \.expression { self.resolveBaseline() }
                self.error = field == \.expression ? ToolboxCronEngine.Failure.tooLong.localizedDescription : "日期或时间输入过长。"
                return
            }
            self[keyPath: field] = value
            if field != \.expression { self.resolveBaseline() }
        })
    }

    func setZone(_ newZone: Zone, revision: UUID) {
        guard revision == self.revision, zone.id != newZone.id else { return }
        invalidate()
        zone = newZone
        resolveBaseline()
    }

    func useNow(_ date: Date = .now) {
        invalidate()
        editorID = UUID()
        let clock = Self.clock(date, in: zone)
        day = clock.day
        time = clock.time
        resolveBaseline()
    }

    func choose(_ occurrence: Occurrence, revision: UUID) {
        guard revision == self.revision, occurrences.contains(where: { $0.id == occurrence.id }) else { return }
        invalidate()
        selected = occurrence.id
    }

    // Only a real instant in this zone can be used as a baseline. Leave folds unselected.
    private func resolveBaseline() {
        selected = nil
        occurrences = []
        guard let wall = try? Clock.wallTime(day: day, time: time) else { return }
        let matches = Clock.occurrences(of: wall, in: zone.zone)
        if matches.count == 1 { selected = matches.first?.id }
        else { occurrences = matches }
    }

    private static func clock(_ date: Date, in zone: Zone) -> Clock {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone.zone
        return Clock(date, calendar: calendar)
    }

    @discardableResult
    func preview() -> Task<Void, Never>? {
        invalidate()
        guard let selected else {
            do { _ = try Clock.wallTime(day: day, time: time) }
            catch { self.error = error.rawValue; return nil }
            error = occurrences.isEmpty ? "所选时区跳过了这个当地时间，请更换日期或时间。" : "基准时间出现两次，请选择其中一次。"
            return nil
        }
        let request = revision
        let task = Task { [weak self, engine, expression, zone] in
            defer { if self?.revision == request { self?.worker = nil } }
            do {
                let dates = try await engine(expression, selected, zone.zone)
                guard !Task.isCancelled, self?.revision == request else { return }
                let rule = expression.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
                self?.output = Output(rule: rule, zoneName: zone.name, baseline: Self.clock(selected, in: zone).label,
                                      rows: dates.map { Self.clock($0, in: zone).label })
            } catch {
                guard !Task.isCancelled, self?.revision == request, !(error is CancellationError) else { return }
                self?.error = (error as? ToolboxCronEngine.Failure)?.errorDescription ?? "无法计算触发时间，请检查输入后重试。"
            }
        }
        worker = task
        return task
    }

    func copy(_ outputID: UUID, to board: NSPasteboard) {
        guard output?.id == outputID, let text = output?.notice else { return }
        board.clearContents()
        feedback = Feedback(success: board.setString(text, forType: .string))
    }

    func clearFeedback(_ id: UUID) {
        if feedback?.id == id { feedback = nil }
    }

    private func invalidate() {
        revision = UUID()
        worker?.cancel()
        worker = nil
        output = nil
        error = nil
        feedback = nil
    }

    func cancel() {
        invalidate()
        editorID = UUID()
    }

    func clear() {
        cancel()
        expression = ""
        zone = local
        day = ""
        time = ""
        occurrences = []
        selected = nil
    }
}
