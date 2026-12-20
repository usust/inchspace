import AppKit
import Combine
import CoreAudio

nonisolated struct PetQuietHours: Codable, Equatable {
    var enabled = false
    var start = 23 * 60
    var end = 8 * 60
    var fullScreen = false

    func contains(minute: Int, isFullScreen: Bool) -> Bool {
        if fullScreen && isFullScreen { return true }
        guard enabled else { return false }
        if start == end { return true }
        return start < end ? start <= minute && minute < end : minute >= start || minute < end
    }
}

/// AppKit exposes presentation flags for the active app. No window list, screenshots or input event taps.
@MainActor
final class PetEnvironment {
    private var changes: AnyCancellable?
    private var periodic: Task<Void, Never>?

    deinit { periodic?.cancel() }

    func update(visible: Bool, schedule: PetQuietHours, kinds: Set<PetAlertKind>,
                apply: @escaping @MainActor (Bool, PetMood) -> Void) {
        changes = nil
        periodic?.cancel()
        periodic = nil
        guard visible, schedule.enabled || schedule.fullScreen || !kinds.isDisjoint(with: [.idle, .night, .music]) else {
            apply(false, .normal)
            return
        }
        func refresh() {
            let time = Calendar.current.dateComponents([.hour, .minute], from: Date())
            let hour = time.hour ?? 0
            let quiet = schedule.contains(minute: hour * 60 + (time.minute ?? 0),
                                          isFullScreen: NSApp.currentSystemPresentationOptions.contains(.fullScreen))
            if !quiet, kinds.contains(.music),
               (try? AudioHardwareSystem.shared.processes.contains { (try? $0.isRunningOutput) == true }) == true {
                apply(false, .music)
            } else if kinds.contains(.idle), let anyInput = CGEventType(rawValue: UInt32.max),
                      CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) >= 300 {
                apply(quiet, .idle)
            } else if kinds.contains(.night), hour >= 23 || hour < 6 {
                apply(quiet, .night)
            } else { apply(quiet, .normal) }
        }
        refresh()
        let center = NSWorkspace.shared.notificationCenter
        changes = center.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .merge(with: center.publisher(for: NSWorkspace.didActivateApplicationNotification),
                   center.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main).sink { _ in refresh() }
        periodic = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(kinds.contains(.music) || schedule.fullScreen ? 3 : 10)) }
                catch { return }
                refresh()
            }
        }
    }
}
