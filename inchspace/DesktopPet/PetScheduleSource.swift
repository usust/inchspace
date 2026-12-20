import EventKit
import Foundation

/// Keep EventKit objects inside the store. A recurring item can reuse its identifier.
nonisolated struct PetScheduledItem: Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let identifier: String
        let date: Date
    }

    let id: ID
    let title: String
    var eventEnd: Date?
    var meeting: URL?
    var canComplete = false

    var alertDate: Date { eventEnd == nil ? id.date : id.date.addingTimeInterval(-300) }
    var expires: Date { eventEnd ?? id.date.addingTimeInterval(86_400) }

    static func dueDate(_ components: DateComponents?, localTimeZone: TimeZone = .autoupdatingCurrent) -> Date? {
        guard var components, components.year != nil, components.month != nil, components.day != nil else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = components.timeZone ?? localTimeZone
        // Date-only reminders have no clock time. Use 09:00 in the item's local day.
        if components.hour == nil && components.minute == nil { components.hour = 9 }
        return calendar.date(from: components)
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let meetingHosts = [
        "meet.google.com", "zoom.us", "zoom.com", "zoomgov.com", "teams.microsoft.com", "teams.live.com",
        "teams.cloud.microsoft", "webex.com", "meeting.tencent.com", "voovmeeting.com", "vc.feishu.cn",
        "vc.larksuite.com", "meeting.dingtalk.com", "facetime.apple.com", "meet.jit.si", "whereby.com"
    ]

    /// Invitations can be untrusted. Never offer arbitrary URLs from notes as a join action.
    static func meetingLink(url: URL?, location: String?, notes: String?) -> URL? {
        func supported(_ link: URL) -> Bool {
            guard link.scheme?.lowercased() == "https", let host = link.host?.lowercased(),
                  link.user == nil, link.password == nil, link.port == nil || link.port == 443,
                  link.path.count > 1 else { return false }
            return meetingHosts.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        if let url, supported(url) { return url }
        for text in [location, notes].compactMap({ $0 }) {
            let range = NSRange(text.startIndex..., in: text)
            if let link = detector?.matches(in: text, range: range).compactMap(\.url).first(where: supported) {
                return link
            }
        }
        return nil
    }
}

nonisolated enum PetScheduleError: LocalizedError {
    case denied, unavailable, changed, cannotOpen

    var errorDescription: String? {
        switch self {
        case .denied: "请在系统设置的「隐私与安全性」中允许完全访问。"
        case .unavailable: "暂时无法读取，稍后会自动重试。"
        case .changed: "这条提醒事项已变更，请在「提醒事项」中查看。"
        case .cannotOpen: "无法打开，请在「日历」中查看。"
        }
    }
}

actor PetScheduleSource {
    private let events: Bool
    private lazy var store = EKEventStore()
    private var requested = false

    init(events: Bool) { self.events = events }

    func items(now: Date) async throws -> [PetScheduledItem] {
        try Task.checkCancellation()
        let status = EKEventStore.authorizationStatus(for: events ? .event : .reminder)
        if !requested && (status == .notDetermined || status == .writeOnly) {
            requested = true
            if events { _ = try await store.requestFullAccessToEvents() }
            else { _ = try await store.requestFullAccessToReminders() }
        }
        try Task.checkCancellation()
        guard EKEventStore.authorizationStatus(for: events ? .event : .reminder) == .fullAccess else {
            throw PetScheduleError.denied
        }
        if events {
            let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-300),
                                                      end: now.addingTimeInterval(600), calendars: nil)
            return store.events(matching: predicate).compactMap { event in
                guard !event.isAllDay, event.status != .canceled, let start = event.startDate, let end = event.endDate,
                      end > now, start > now.addingTimeInterval(-300),
                      event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true
                else { return nil }
                return PetScheduledItem(id: .init(identifier: event.calendarItemIdentifier, date: start),
                                        title: event.title ?? "日程", eventEnd: end,
                                        meeting: PetScheduledItem.meetingLink(url: event.url, location: event.location, notes: event.notes))
            }
        }

        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: now.addingTimeInterval(-86_400),
                                                             ending: now.addingTimeInterval(300), calendars: nil)
        return try await withCheckedThrowingContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                guard let reminders else { continuation.resume(throwing: PetScheduleError.unavailable); return }
                continuation.resume(returning: reminders.compactMap(Self.item))
            }
        }
    }

    private nonisolated static func item(_ reminder: EKReminder) -> PetScheduledItem? {
        guard !reminder.isCompleted, let due = PetScheduledItem.dueDate(reminder.dueDateComponents) else { return nil }
        return PetScheduledItem(id: .init(identifier: reminder.calendarItemIdentifier, date: due),
                                title: reminder.title ?? "提醒事项", canComplete: reminder.calendar?.allowsContentModifications == true)
    }

    func complete(_ item: PetScheduledItem) throws {
        try Task.checkCancellation()
        guard !events, EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { throw PetScheduleError.denied }
        guard item.canComplete,
              let current = store.calendarItem(withIdentifier: item.id.identifier) as? EKReminder,
              Self.item(current) == item else { throw PetScheduleError.changed }
        current.isCompleted = true
        do { try store.save(current, commit: true) }
        catch { store.reset(); throw error }
    }
}
