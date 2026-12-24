import AppKit
import Combine
import CoreAudio
import CoreGraphics
import IOKit.ps
import Network

extension PetAlertAction {
    static func settings(_ title: String, _ pane: String) -> PetAlertAction {
        PetAlertAction(title) {
            guard let url = URL(string: "x-apple.systempreferences:\(pane)"), NSWorkspace.shared.open(url) else {
                throw PetSystemError.settings
            }
        }
    }
}

@MainActor
final class PetSystemMonitor: PetAlertMonitor {
    private let kind: PetAlertKind
    private unowned let sink: PetAlertSink
    private var started = false
    private var state = PetSystemSignals()
    private var observers = Set<AnyCancellable>()
    private var powerSource: CFRunLoopSource?
    private var wifi: NWPathMonitor?
    private var disconnect: Task<Void, Never>?
    private var output: PetAudioMonitor?
    private var activity: PetSystemActivity?
    private var mounted: [String: UUID] = [:]

    init(kind: PetAlertKind, sink: PetAlertSink) {
        self.kind = kind
        self.sink = sink
    }

    func start() {
        guard !started else { return }
        started = true
        switch kind {
        case .battery, .unplugged: watchBattery()
        case .disk:
            periodically(every: 300) { $0.checkDisk() }
            checkDisk()
        case .volume: watchVolumes()
        case .network, .wifiRestored: watchNetwork()
        case .headphones:
            output = PetAudioMonitor()
            output?.start { [weak self] route in self?.headphonesChanged(route) }
        case .microphone, .camera:
            activity = PetSystemActivity(camera: kind == .camera) { [weak self] active in self?.inputChanged(active) }
            activity?.start()
        case .display:
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in self?.displaysChanged() }.store(in: &observers)
            displaysChanged()
        case .breakTime:
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
                .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.state = PetSystemSignals() }.store(in: &observers)
            periodically(every: 30) { $0.checkBreak() }
            checkBreak()
        default: break
        }
    }

    func stop() {
        started = false
        observers.removeAll()
        if let powerSource { CFRunLoopSourceInvalidate(powerSource) }
        powerSource = nil
        wifi?.cancel()
        wifi = nil
        disconnect?.cancel()
        disconnect = nil
        output?.stop()
        output = nil
        activity?.stop()
        activity = nil
        mounted.removeAll()
        state = PetSystemSignals()
    }

    isolated deinit { stop() }

    private func periodically(every seconds: TimeInterval, _ check: @escaping (PetSystemMonitor) -> Void) {
        Timer.publish(every: seconds, tolerance: seconds / 10, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in if let self { check(self) } }.store(in: &observers)
    }

    private func watchBattery() {
        // This source is installed only on the main run loop and invalidated before deinit.
        let context = Unmanaged.passUnretained(self).toOpaque()
        powerSource = IOPSNotificationCreateRunLoopSource({ pointer in
            guard let pointer else { return }
            MainActor.assumeIsolated { Unmanaged<PetSystemMonitor>.fromOpaque(pointer).takeUnretainedValue().checkBattery() }
        }, context)?.takeRetainedValue()
        if let powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        else { periodically(every: 60) { $0.checkBattery() } }
        checkBattery()
    }

    private func checkBattery() {
        guard let reading = PetBatteryReading.read() else { sink.status(kind, "未检测到内置电池。"); return }
        sink.status(kind, nil)
        if kind == .unplugged {
            guard state.unplugged(reading) else { return }
            sink.post(PetAlert(kind: kind, title: "已切换到电池供电", detail: "剩余电量 \(reading.percent)%",
                               actions: [.settings("电池设置", "com.apple.Battery-Settings.extension")],
                               isValid: { [weak self] in self?.state.onBattery == true }))
            return
        }
        guard state.changedBattery(reading) else { return }
        let title: String, detail: String, mood: PetMood
        switch reading.state {
        case .low: (title, detail, mood) = ("电量剩余 \(reading.percent)%", "记得接上电源。", .failure)
        case .full: (title, detail, mood) = ("电池已充好", "当前电量 \(reading.percent)%", .success)
        case .charging: (title, detail, mood) = ("开始充电", "当前电量 \(reading.percent)%", .charging)
        case .normal: return
        }
        sink.post(PetAlert(kind: kind, title: title, detail: detail, mood: mood,
                           actions: [.settings("电池设置", "com.apple.Battery-Settings.extension")],
                           isValid: { [weak self] in self?.state.battery == reading.state }))
    }

    private func checkDisk() {
        let root = URL(fileURLWithPath: "/")
        guard let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage else { sink.status(kind, "无法获取启动磁盘空间。"); return }
        sink.status(kind, nil)
        guard state.changedDisk(free: free) else { return }
        let available = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        sink.post(PetAlert(kind: kind, title: "启动磁盘空间不足", detail: "剩余 \(available)", mood: .failure,
                           actions: [.settings("储存空间", "com.apple.settings.Storage"),
                                     PetAlertAction("压缩包清理") { [weak sink] in sink?.open(.archiveCleaner) }],
                           isValid: { [weak self] in self?.state.diskLow == true }))
    }

    private func watchVolumes() {
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: center.publisher(for: NSWorkspace.didUnmountNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                if note.name == NSWorkspace.didMountNotification { volumeMounted(url) }
                else { mounted[url.standardizedFileURL.path] = nil }
            }.store(in: &observers)
    }

    private func volumeMounted(_ url: URL) {
        guard let volume = PetSystemVolume.read(url) else { return }
        let token = UUID()
        mounted[volume.url.path] = token
        let valid: @MainActor () -> Bool = { [weak self] in self?.mounted[volume.url.path] == token }
        sink.post(PetAlert(kind: kind, title: "外接磁盘已接入", detail: volume.name, actions: [
            PetAlertAction("打开") {
                guard valid(), PetSystemVolume.read(volume.url) == volume,
                      NSWorkspace.shared.open(volume.url) else { throw PetSystemError.volume }
            },
            PetAlertAction("推出") {
                guard valid(), PetSystemVolume.read(volume.url) == volume else { throw PetSystemError.volume }
                try NSWorkspace.shared.unmountAndEjectDevice(at: volume.url)
            }
        ], isValid: valid))
    }

    private func watchNetwork() {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        wifi = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let connected = path.status == .satisfied
            Task { @MainActor [weak self, weak monitor] in
                guard let self, let monitor, self.wifi === monitor else { return }
                if self.kind == .wifiRestored {
                    if !connected && self.state.wifi != false { self.sink.networkAlerts?.beginWiFiInterruption() }
                    if self.state.wifiRecovered(connected: connected, uptime: ProcessInfo.processInfo.systemUptime),
                       self.sink.networkAlerts?.handlesWiFiChange(restored: true) != true {
                        self.sink.post(PetAlert(kind: .wifiRestored, title: "Wi-Fi 连接已恢复", mood: .success,
                                                isValid: { [weak self] in self?.state.wifi == true }))
                    }
                    return
                }
                if connected { self.disconnect?.cancel() }
                guard self.state.disconnectedWifi(connected: connected) else { return }
                // Ignore brief handoffs between access points.
                self.disconnect = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard let self, self.state.wifi == false,
                          self.sink.networkAlerts?.handlesWiFiChange(restored: false) != true else { return }
                    self.sink.post(PetAlert(kind: .network, title: "Wi-Fi 已断开", mood: .offline,
                                            actions: [.settings("Wi-Fi 设置", "com.apple.wifi-settings-extension")],
                                            isValid: { [weak self] in self?.state.wifi == false }))
                }
            }
        }
        monitor.start(queue: .main)
    }

    private func headphonesChanged(_ route: PetAudioOutput) {
        let transport = try? AudioHardwareSystem.shared.defaultOutputDevice?.transportType
        let manual = route.uid.flatMap { sink.defaults.dictionary(forKey: "desktopPet.overrides")?[$0] as? String }
        let resolved = PetAudioOutput(uid: route.uid, name: route.name, kind: manual.flatMap(PetOutputKind.init) ?? route.kind)
        guard state.changedHeadphones(resolved, transport: transport) else { return }
        let now = state.headphone
        sink.post(PetAlert(kind: kind, title: now == nil ? "已切离蓝牙耳机" : "已切到蓝牙耳机", detail: route.name,
                           actions: [.settings("声音设置", "com.apple.Sound-Settings.extension")],
                           isValid: { [weak self] in self?.started == true && self?.state.headphone == now }))
    }

    private func inputChanged(_ active: Bool?) {
        guard let active else { sink.status(kind, "暂时无法读取设备状态。"); return }
        sink.status(kind, nil)
        guard state.changedInput(active) else { return }
        let camera = kind == .camera
        let privacy = camera ? "Privacy_Camera" : "Privacy_Microphone"
        let device = camera ? "摄像头" : "麦克风"
        sink.post(PetAlert(kind: kind, title: device + (active ? "正在使用" : "已停止使用"),
                           detail: active ? "可在控制中心查看使用它的应用。" : "",
                           actions: [.settings("隐私设置", "com.apple.preference.security?\(privacy)")],
                           isValid: { [weak self] in self?.started == true && self?.state.inUse == active }))
    }

    private func displaysChanged() {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return }
        var identifiers = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &identifiers, &count) == .success else { return }
        var external = [UInt32: String]()
        for id in identifiers.prefix(Int(count)) where CGDisplayIsBuiltin(id) == 0 {
            external[id] = NSScreen.screens.first {
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 == id
            }?.localizedName ?? "外接显示器"
        }
        let change = state.changedDisplays(external)
        guard !change.added.isEmpty || !change.removed.isEmpty else { return }
        let adding = !change.added.isEmpty
        sink.post(PetAlert(kind: kind, title: adding ? "显示器已连接" : "显示器已断开",
                           detail: (adding ? change.added : change.removed).joined(separator: "、"),
                           actions: [.settings("显示器设置", "com.apple.Displays-Settings.extension")],
                           isValid: { [weak self, external] in self?.state.displays == external }))
    }

    private func checkBreak() {
        guard let anyInput = CGEventType(rawValue: UInt32.max) else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        guard state.shouldRest(uptime: ProcessInfo.processInfo.systemUptime, idle: idle, minutes: sink.breakMinutes) else { return }
        sink.post(breakAlert())
    }

    private func breakAlert() -> PetAlert {
        PetAlert(kind: kind, title: "起来活动一下吧", detail: "已经工作 \(sink.breakMinutes) 分钟了，喝口水，看看远处。",
                 actions: [PetAlertAction("5 分钟后提醒") { [weak self] in
                     guard let self else { return }
                     sink.snooze(breakAlert(), minutes: 5)
                 }])
    }
}

private nonisolated enum PetSystemError: LocalizedError {
    case settings, volume
    var errorDescription: String? {
        switch self {
        case .settings: "无法打开系统设置。"
        case .volume: "磁盘已断开或已更改，请在访达中查看。"
        }
    }
}
