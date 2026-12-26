import AppKit
import SwiftUI

struct PetDesktopOverlay: View {
    let sprite: PetSprite
    let activity: PetActivity?
    let missed: Bool

    var body: some View {
        sprite
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if let activity {
                    ZStack {
                        Circle().fill(.regularMaterial)
                        if let fraction = activity.fraction {
                            Circle().stroke(.secondary.opacity(0.18), lineWidth: 3)
                            Circle().trim(from: 0, to: fraction).stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        Image(systemName: activity.kind.symbol).font(.system(size: 12, weight: .semibold))
                    }.frame(width: 25, height: 25).padding(5).shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                }
            }
            .overlay(alignment: .topTrailing) {
                if missed {
                    Circle().fill(.red).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(.white, lineWidth: 1.5)).shadow(radius: 1).padding(8)
                }
            }
    }
}

@MainActor
private final class PetCommandItem: NSMenuItem {
    private var run: (() -> Void)?

    convenience init(_ title: String, symbol: String? = nil, run: @escaping () -> Void) {
        self.init(title: title, action: #selector(performItem), keyEquivalent: "")
        self.run = run
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    // A live AppKit copy can retain the command. An archived item has no restorable closure.
    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        if let item = copy as? PetCommandItem {
            item.run = run
            item.target = item
        }
        return copy
    }

    required convenience init(coder: NSCoder) {
        self.init(title: "", action: nil, keyEquivalent: "")
        isEnabled = false
    }

    @objc private func performItem() { run?() }
}

private final class PetCommandMenu: NSMenu, NSMenuDelegate {
    weak var pet: DesktopPetController?
    func menuWillOpen(_ menu: NSMenu) { pet?.menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { pet?.menuOpen = false }
}

extension DesktopPetController {
    var activeBuiltIn: PetCharacter? {
        if alerts.enabled.contains(.customPet), alerts.style.custom != nil { return nil }
        return alerts.style.builtIn(character, kinds: alerts.enabled)
    }

    func makeMenu() -> NSMenu? {
        let selected = alerts.options.menu
        guard !selected.isEmpty else { return nil }
        alerts.pruneInvalid()
        let menu = PetCommandMenu(title: "桌面宠物")
        menu.pet = self
        menu.delegate = menu
        if !alerts.missed.isEmpty {
            let missed = PetCommandItem("错过的提醒（\(alerts.missed.count)）", symbol: "bell.badge") {}
            missed.submenu = missedMenu()
            menu.addItem(missed)
        }
        let groups: [[PetShortcut]] = [[.greet, .launchpad, .translate, .clipboard, .terminal, .chat, .favorites],
                                       [.focus, .countdown, .mute, .privacy], [.character, .posture, .settings, .hide]]
        for group in groups {
            let commands = group.filter { selected.contains($0) && alerts.available($0) }.compactMap { command($0) }
            if !commands.isEmpty && !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in commands { menu.addItem(item) }
        }
        return menu.items.isEmpty ? nil : menu
    }

    private func command(_ item: PetShortcut) -> NSMenuItem? {
        let command = PetCommandItem(item.rawValue) { [weak self] in self?.run(item) }
        let submenu = NSMenu()
        switch item {
        case .character:
            let current = activeBuiltIn
            for pet in PetCharacter.allCases {
                let choice = PetCommandItem(pet.title) { [weak self] in self?.choose(pet) }
                choice.state = pet == current ? .on : .off
                submenu.addItem(choice)
            }
        case .posture:
            let style = alerts.style
            guard style.supportsRest(for: character, kinds: alerts.enabled) else { return nil }
            for posture in PetPosture.allCases {
                let choice = PetCommandItem(posture.title) { [weak style] in style?.posture = posture }
                choice.state = posture == style.posture ? .on : .off
                submenu.addItem(choice)
            }
        case .favorites:
            let list = PinnedTools(rawValue: alerts.defaults.string(forKey: PinnedTools.storageKey) ?? "").destinations
            guard !list.isEmpty else { return nil }
            for tool in list {
                submenu.addItem(PetCommandItem(tool.title, symbol: tool.systemImage) { [weak alerts] in alerts?.open(tool) })
            }
        case .mute:
            if alerts.mutedUntil != nil {
                submenu.addItem(PetCommandItem("恢复提醒") { [weak alerts] in alerts?.mute(until: nil) })
                submenu.addItem(.separator())
            }
            for duration in PetMuteDuration.allCases {
                submenu.addItem(PetCommandItem(duration.rawValue) { [weak alerts] in alerts?.mute(until: duration.end()) })
            }
        case .privacy: command.state = alerts.options.privateMode ? .on : .off
        case .focus:
            command.title = alerts.companion.sessions[.focus] == nil ? "专注 \(alerts.options.focusMinutes) 分钟" : "结束专注计时"
        case .countdown:
            if alerts.companion.sessions[.countdown] != nil { command.title = "结束倒计时" }
            else {
                for minutes in [5, 10, 30, 60] {
                    submenu.addItem(PetCommandItem("\(minutes) 分钟") { [weak alerts] in alerts?.companion.begin(.countdown, minutes: minutes) })
                }
            }
        default: break
        }
        if !submenu.items.isEmpty { command.submenu = submenu }
        return command
    }

    private func missedMenu() -> NSMenu {
        let menu = NSMenu()
        for item in alerts.missed {
            let time = item.date.formatted(date: .omitted, time: .shortened)
            let title = item.title(privateMode: alerts.options.privateMode, detailsVisible: alerts.revealsDetails)
                .replacingOccurrences(of: "\n", with: " ")
            let id = item.id
            menu.addItem(PetCommandItem("\(time)   \(title.prefix(42))", symbol: item.alert?.kind.symbol ?? "envelope") { [weak self] in
                Task { [weak self] in
                    guard let self else { return }
                    await alerts.replay(id, mail: mailAlerts)
                }
            })
        }
        if !menu.items.isEmpty {
            menu.addItem(.separator())
            menu.addItem(PetCommandItem("清空提醒", symbol: "xmark.circle") { [weak alerts] in alerts?.clearMissed() })
        }
        return menu
    }

    func showMissed(at point: CGPoint) {
        alerts.pruneInvalid()
        guard let view = panel?.contentView, !alerts.missed.isEmpty else { return }
        menuOpen = true
        defer { menuOpen = false }
        missedMenu().popUp(positioning: nil, at: point, in: view)
    }
}
