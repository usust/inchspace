import Foundation
import Darwin

nonisolated struct SystemToolError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

nonisolated enum SystemToolCommand {
    static func run(_ path: String, _ arguments: [String]) throws -> (Int32, String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

nonisolated struct SleepConfiguration: Sendable {
    var batterySleep = 30
    var batteryDisplay = 5
    var powerSleep = 0
    var powerDisplay = 10
    var hasBattery = true
    var screenSaver = ScreenSaverDelay()

    var screenSaverWarning: String? {
        guard let seconds = screenSaver.seconds ?? screenSaver.inheritedSeconds, seconds > 0 else { return nil }
        let sources = [("电池供电", hasBattery ? batteryDisplay : 0), ("接通电源", powerDisplay)].compactMap { name, minutes in
            minutes > 0 && minutes <= seconds / 60 ? name : nil
        }
        guard !sources.isEmpty else { return nil }
        return "\(sources.joined(separator: "和"))时，屏幕可能在屏保启动前休眠。"
    }

    private func powerArguments(from current: Self?) -> [String] {
        var commands: [String] = []
        func append(_ source: String, sleep: KeyPath<Self, Int>, display: KeyPath<Self, Int>) {
            var fields = [source]
            if self[keyPath: sleep] != current?[keyPath: sleep] { fields.append("sleep \(self[keyPath: sleep])") }
            if self[keyPath: display] != current?[keyPath: display] { fields.append("displaysleep \(self[keyPath: display])") }
            if fields.count > 1 { commands.append(fields.joined(separator: " ")) }
        }
        if hasBattery { append("-b", sleep: \.batterySleep, display: \.batteryDisplay) }
        append("-c", sleep: \.powerSleep, display: \.powerDisplay)
        return commands
    }

    func commands(from current: Self?) -> String {
        var lines = powerArguments(from: current).map { "sudo pmset \($0)" }
        if !lines.isEmpty { lines.append("pmset -g custom") }
        if screenSaver.access == .editable, screenSaver.seconds != current?.screenSaver.seconds {
            lines.append(screenSaver.command)
        }
        return lines.joined(separator: "\n")
    }

    /// Keep pending edits after an error without turning unrelated system changes into edits.
    func keepingEdits(from original: Self, to requested: Self) -> Self {
        var draft = self
        for field in [\Self.batterySleep, \.batteryDisplay, \.powerSleep, \.powerDisplay] {
            if original[keyPath: field] != requested[keyPath: field] { draft[keyPath: field] = requested[keyPath: field] }
        }
        if screenSaver.access == .editable, requested.screenSaver.seconds != original.screenSaver.seconds {
            draft.screenSaver.seconds = requested.screenSaver.seconds
        }
        return draft
    }

    /// pmset may omit a power source or an individual field. Only the settings editor needs defaults.
    nonisolated struct Times: Sendable {
        var sleep: Int?
        var display: Int?
    }

    static func readings(_ output: String) -> (battery: Times, power: Times) {
        var result = (battery: Times(), power: Times())
        var source = ""
        for line in output.components(separatedBy: .newlines) {
            if line.contains("Battery Power:") { source = "battery" }
            else if line.contains("AC Power:") { source = "power" }
            else if line.trimmingCharacters(in: .whitespaces).hasSuffix(":") { source = "" }
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 2, let value = Int(fields[1]) else { continue }
            if fields[0] == "sleep" {
                if source == "battery" { result.battery.sleep = value }
                if source == "power" { result.power.sleep = value }
            } else if fields[0] == "displaysleep" {
                if source == "battery" { result.battery.display = value }
                if source == "power" { result.power.display = value }
            }
        }
        return result
    }

    static func parse(_ output: String) -> SleepConfiguration {
        let times = readings(output)
        let defaults = SleepConfiguration()
        return SleepConfiguration(batterySleep: times.battery.sleep ?? defaults.batterySleep,
                                  batteryDisplay: times.battery.display ?? defaults.batteryDisplay,
                                  powerSleep: times.power.sleep ?? defaults.powerSleep,
                                  powerDisplay: times.power.display ?? defaults.powerDisplay,
                                  hasBattery: times.battery.sleep != nil || times.battery.display != nil)
    }

    static func loadOutput() throws -> String {
        let (status, output) = try SystemToolCommand.run("/usr/bin/pmset", ["-g", "custom"])
        guard status == 0 else { throw SystemToolError(message: output) }
        return output
    }

    static func load() throws -> SleepConfiguration {
        var settings = try parse(loadOutput())
        settings.screenSaver = ScreenSaverPreferences.system.load()
        return settings
    }

    func apply(from current: Self, preferences: ScreenSaverPreferences = .system,
               run: (String, [String]) throws -> (Int32, String) = SystemToolCommand.run) throws {
        let changesScreenSaver = screenSaver.seconds != current.screenSaver.seconds
        if changesScreenSaver, current.screenSaver.access != .editable {
            throw SystemToolError(message: "当前无法修改屏保启动时间，请重新读取配置。")
        }
        let arguments = powerArguments(from: current)
        if !arguments.isEmpty {
            if changesScreenSaver { try preferences.validate(screenSaver.seconds) }
            guard [batterySleep, batteryDisplay, powerSleep, powerDisplay].allSatisfy({ (0...1440).contains($0) }) else {
                throw SystemToolError(message: "睡眠时间必须在 0 到 1440 分钟之间。")
            }
            // Only validated integers enter this fixed administrator command.
            let command = arguments.map { "/usr/bin/pmset \($0)" }.joined(separator: " && ")
            let script = "do shell script \"\(command)\" with administrator privileges"
            let (status, output) = try run("/usr/bin/osascript", ["-e", script])
            guard status == 0 else { throw SystemToolError(message: output.contains("-128") ? "已取消授权。" : output) }
        }
        // Save as the signed-in user, and only after any administrator prompt succeeds.
        if changesScreenSaver {
            try preferences.save(screenSaver.seconds)
        }
    }
}

nonisolated struct OccupiedPort: Identifiable, Hashable, Sendable {
    let pid: Int32
    let process: String
    let transport: String
    let address: String
    var id: String { "\(pid)|\(transport)|\(address)" }
    var port: String { address.components(separatedBy: ":").last ?? address }
}

nonisolated enum PortService {
    static func parse(_ output: String) -> [OccupiedPort] {
        var pid: Int32 = 0
        var command = ""
        var transport = ""
        var entries = Set<OccupiedPort>()
        for line in output.components(separatedBy: .newlines) {
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p": pid = Int32(value) ?? 0; command = ""; transport = ""
            case "c": command = value
            case "f": transport = ""
            case "P": transport = value
            case "n":
                if pid > 0, ["TCP", "UDP"].contains(transport), !value.contains("->"),
                   let portString = value.split(separator: ":").last,
                   let port = Int(portString), (1...65535).contains(port) {
                    entries.insert(OccupiedPort(pid: pid, process: command, transport: transport, address: value))
                }
            default: break
            }
        }
        return entries.sorted {
            let lhs = Int($0.port) ?? 0, rhs = Int($1.port) ?? 0
            if lhs != rhs { return lhs < rhs }
            return $0.id < $1.id
        }
    }

    static func load() throws -> [OccupiedPort] {
        let (status, output) = try SystemToolCommand.run("/usr/sbin/lsof", ["-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-FpcfPn"])
        guard status == 0 || (status == 1 && output.isEmpty) else { throw SystemToolError(message: output) }
        let (udpStatus, udpOutput) = try SystemToolCommand.run("/usr/sbin/lsof", ["-nP", "-iUDP", "-FpcfPn"])
        guard udpStatus == 0 || (udpStatus == 1 && udpOutput.isEmpty) else { throw SystemToolError(message: udpOutput) }
        return parse(output + "\n" + udpOutput)
    }

    static func terminate(_ entry: OccupiedPort) throws {
        guard entry.pid > 1, entry.pid != ProcessInfo.processInfo.processIdentifier else {
            throw SystemToolError(message: "不能结束系统核心进程或寸空间自身。")
        }
        guard try load().contains(entry) else { throw SystemToolError(message: "端口占用已变化，请刷新后重试。") }
        guard Darwin.kill(entry.pid, SIGTERM) == 0 else {
            throw SystemToolError(message: "结束进程失败：\(String(cString: strerror(errno)))。其他用户或系统进程可能需要管理员权限。")
        }
    }
}

nonisolated struct PortProcessTarget: Identifiable {
    let port: OccupiedPort
    let occupied: [OccupiedPort]
    var id: Int32 { port.pid }
    var name: String { "\(port.process)（PID \(id)，\(Set(occupied.map(\.port)).count) 个端口）" }

    /// Keep the selected endpoint as the identity check for PortService.terminate.
    static func targets(for selected: [OccupiedPort], all: [OccupiedPort]) -> [Self] {
        let byProcess = Dictionary(grouping: all, by: \.pid)
        var seen = Set<Int32>()
        return selected.compactMap { port in
            guard seen.insert(port.pid).inserted else { return nil }
            return Self(port: port, occupied: byProcess[port.pid] ?? [port])
        }
    }
}
