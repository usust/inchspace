import AppKit
import Combine
import CoreAudio
import IOKit

nonisolated struct PetLoadReading {
    let user, system, idle, nice: UInt32

    static func read() -> Self? {
        var info = host_cpu_load_info()
        let size = MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: size) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = info.cpu_ticks
        return Self(user: ticks.0, system: ticks.1, idle: ticks.2, nice: ticks.3)
    }

    func utilization(after previous: Self) -> Double? {
        let used = Double(user &- previous.user) + Double(system &- previous.system) + Double(nice &- previous.nice)
        let total = used + Double(idle &- previous.idle)
        return total == 0 ? nil : used / total
    }
}

nonisolated struct PetLoadState {
    private var busySamples = 0
    private(set) var alerted = false

    mutating func update(_ utilization: Double) -> Bool {
        if utilization < 0.70 { alerted = false }
        busySamples = utilization > 0.85 ? busySamples + 1 : 0
        guard busySamples >= 3, !alerted else { return false }
        alerted = true
        return true
    }

    static func volumeLow(free: Int64, total: Int64, previouslyLow: Bool) -> Bool {
        free >= 0 && total > 0 && Double(free) / Double(total) < (previouslyLow ? 0.12 : 0.10)
    }
}

/// Match only an active audio device. Do not report power from an unrelated mouse, keyboard or case.
nonisolated enum PetAccessoryPower {
    static func percent(_ properties: [String: Any], name: String) -> Int? {
        guard !name.isEmpty, ["Product", "DeviceName", "Name", "Bluetooth Product Name"].contains(where: {
            (properties[$0] as? String)?.localizedCaseInsensitiveCompare(name) == .orderedSame
        }) else { return nil }
        return ["BatteryPercentLeft", "BatteryPercentRight", "BatteryPercent", "BatteryLevel"]
            .compactMap { properties[$0] as? Int }.filter { (0...100).contains($0) }.min()
    }

    static func read(name: String) -> Int? {
        for service in ["AppleDeviceManagementHIDEventService", "IOBluetoothDevice", "IOBluetoothHIDDriver", "AppleBluetoothHIDEventService"] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(service), &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while true {
                let device = IOIteratorNext(iterator)
                guard device != 0 else { break }
                defer { IOObjectRelease(device) }
                var values: Unmanaged<CFMutableDictionary>?
                guard IORegistryEntryCreateCFProperties(device, &values, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                      let dictionary = values?.takeRetainedValue() as? [String: Any] else { continue }
                if let level = percent(dictionary, name: name) { return level }
            }
        }
        return nil
    }
}

@MainActor
final class PetDeviceMonitor: PetAlertMonitor {
    private let kind: PetAlertKind
    private unowned let sink: PetAlertSink
    private var timer: AnyCancellable?
    private var observed: AnyCancellable?
    private var pressure: (any DispatchSourceMemoryPressure)?
    private var audio: PetAudioMonitor?
    private var reading: PetLoadReading?
    private var usage = PetLoadState()
    private var active = false
    private var headphones: PetAudioOutput?
    private var checked: Task<Void, Never>?
    private var reported: [UInt64: PetSystemVolume] = [:]

    init(kind: PetAlertKind, sink: PetAlertSink) { self.kind = kind; self.sink = sink }
    isolated deinit { stop() }

    func start() {
        switch kind {
        case .cpu:
            observed = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in
                    self?.resetCPU()
                    self?.sampleCPU()
                }
            sampleCPU()
            every(10) { $0.sampleCPU() }
        case .memory:
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
            pressure = source
            source.setEventHandler { [weak self] in
                guard let self, let event = self.pressure?.data else { return }
                self.signal(!event.intersection([.warning, .critical]).isEmpty, title: "内存压力较高", mood: .sweating)
            }
            source.resume()
        case .thermal:
            observed = NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.thermal() }
            thermal()
        case .headphoneBattery:
            audio = PetAudioMonitor()
            audio?.start { [weak self] value in
                self?.clearBatteryAlert()
                self?.headphones = value
                self?.checkHeadphones()
            }
            every(90) { $0.checkHeadphones() }
        case .externalSpace:
            let center = NSWorkspace.shared.notificationCenter
            observed = center.publisher(for: NSWorkspace.didMountNotification).merge(with: center.publisher(for: NSWorkspace.didUnmountNotification))
                .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.checkVolumes() }
            every(300) { $0.checkVolumes() }
            checkVolumes()
        default: break
        }
    }

    func stop() {
        observed = nil
        timer = nil
        pressure?.cancel()
        pressure = nil
        checked?.cancel()
        audio?.stop()
        audio = nil
    }

    private func every(_ seconds: Double, run: @escaping (PetDeviceMonitor) -> Void) {
        timer = Timer.publish(every: seconds, tolerance: seconds / 10, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in if let self { run(self) } }
    }

    private func resetCPU() {
        reading = nil
        usage = PetLoadState()
        signal(false, title: "CPU 持续繁忙", mood: .sweating)
    }

    private func sampleCPU() {
        let previous = reading
        reading = .read()
        guard let reading else {
            resetCPU()
            sink.status(kind, "暂时无法读取 CPU 使用率。")
            return
        }
        sink.status(kind, nil)
        guard let previous, let load = reading.utilization(after: previous) else { return }
        _ = usage.update(load)
        signal(usage.alerted, title: "CPU 持续繁忙", mood: .sweating)
    }

    private func thermal() {
        let hot = [.serious, ProcessInfo.ThermalState.critical].contains(ProcessInfo.processInfo.thermalState)
        signal(hot, title: "Mac 温度较高，留意散热", mood: .hot)
    }

    private func signal(_ value: Bool, title: String, mood: PetMood) {
        guard active != value else { return }
        active = value
        sink.setActivity(kind, id: "system", title: value ? title : nil, mood: mood)
        guard value else { sink.pruneInvalid(); return }
        sink.post(PetAlert(kind: kind, title: title, mood: mood, actions: [PetAlertAction("活动监视器") {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor"),
                  NSWorkspace.shared.open(url) else { throw CocoaError(.fileNoSuchFile) }
        }], isValid: { [weak self] in self?.active == true }))
    }

    private func clearBatteryAlert() {
        guard active else { return }
        active = false
        sink.pruneInvalid()
    }

    private func checkHeadphones() {
        checked?.cancel()
        let transport = try? AudioHardwareSystem.shared.defaultOutputDevice?.transportType
        guard let route = headphones, route.kind == .headphones,
              transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE else {
            clearBatteryAlert()
            sink.status(kind, "等待蓝牙耳机成为默认输出。")
            return
        }
        checked = Task { [weak self] in
            let level = await Task.detached(priority: .utility) { PetAccessoryPower.read(name: route.name) }.value
            guard !Task.isCancelled, let self, route == headphones else { return }
            guard let level else {
                clearBatteryAlert()
                sink.status(kind, "系统未提供这副耳机的电量。")
                return
            }
            sink.status(kind, nil)
            if level > 25 { clearBatteryAlert() }
            guard !active, level <= 20 else { return }
            active = true
            sink.post(PetAlert(kind: kind, title: "耳机剩余电量 \(level)%", detail: route.name, mood: .charging,
                               isValid: { [weak self] in self?.active == true && self?.headphones == route }))
        }
    }

    private func checkVolumes() {
        checked?.cancel()
        let marked = Set(reported.keys)
        checked = Task { [weak self] in
            let low = await Task.detached(priority: .utility) {
                var result: [UInt64: PetSystemVolume] = [:]
                let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
                let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
                for url in urls {
                    guard let volume = PetSystemVolume.read(url), let info = try? url.resourceValues(forKeys: keys),
                          info.volumeIsLocal == true, let total = info.volumeTotalCapacity, let free = info.volumeAvailableCapacity,
                          PetLoadState.volumeLow(free: Int64(free), total: Int64(total), previouslyLow: marked.contains(volume.mediaID)) else { continue }
                    result[volume.mediaID] = volume
                }
                return result
            }.value
            guard let self, !Task.isCancelled else { return }
            reported = low
            for (id, volume) in low where !marked.contains(id) {
                sink.post(PetAlert(kind: kind, title: "外接磁盘空间不足 10%", detail: volume.name, mood: .failure,
                                   actions: [PetAlertAction("打开磁盘") {
                    guard PetSystemVolume.read(volume.url) == volume, NSWorkspace.shared.open(volume.url) else { throw PetFileError.changed }
                }], isValid: { [weak self] in self?.reported[id] == volume }))
            }
            sink.pruneInvalid()
        }
    }
}
