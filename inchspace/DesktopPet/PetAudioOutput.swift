import AppKit
import Combine
import CoreAudio
import IOKit.audio

nonisolated enum PetOutputKind: String, Equatable, Sendable {
    case headphones, speaker, unknown
}

nonisolated struct PetAudioOutput: Equatable, Sendable {
    let uid: String?
    let name: String
    let kind: PetOutputKind

    static let unavailable = PetAudioOutput(uid: nil, name: "暂无输出设备", kind: .unknown)
}

/// 只使用默认输出的元数据。端口选择和流终端由驱动提供，优先于用户可修改的设备名。
nonisolated struct PetAudioDevice {
    var uid: String?
    var name: String?
    var model: String?
    var transport: UInt32?
    var source: UInt32?
    var jackConnected: Bool?
    var terminals: [UInt32] = []

    var output: PetAudioOutput {
        let title = [name, model].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "未命名输出设备"
        return PetAudioOutput(uid: routeUID, name: title, kind: kind)
    }

    /// 有些 Mac 插拔耳机时只切换端口，沿用同一设备。按端口记住用户指定的装饰。
    private var routeUID: String? {
        guard let uid, !uid.isEmpty else { return nil }
        var route = uid
        if let source { route += "#source=\(source)" }
        if let jackConnected { route += "#jack=\(jackConnected)" }
        if transport == kAudioDeviceTransportTypeBuiltIn { route += "#\(kind.rawValue)" }
        return route
    }

    private var kind: PetOutputKind {
        if transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate {
            return .unknown
        }
        switch source {
        case UInt32(kIOAudioSelectorControlSelectionValueHeadphones): return .headphones
        case UInt32(kIOAudioSelectorControlSelectionValueInternalSpeaker),
             UInt32(kIOAudioSelectorControlSelectionValueExternalSpeaker): return .speaker
        default: break
        }

        // 部分驱动（包括 Mac 内置扬声器）返回 IOKit 的数字终端类型。
        let headphones = terminals.contains {
            [kAudioStreamTerminalTypeHeadphones, UInt32(OUTPUT_HEADPHONES), UInt32(BIDIRECTIONAL_HEADSET)].contains($0)
        }
        let speakers = terminals.contains {
            [kAudioStreamTerminalTypeSpeaker, kAudioStreamTerminalTypeLFESpeaker,
             kAudioStreamTerminalTypeReceiverSpeaker, kAudioStreamTerminalTypeHDMI,
             kAudioStreamTerminalTypeDisplayPort, UInt32(OUTPUT_SPEAKER), UInt32(OUTPUT_DESKTOP_SPEAKER),
             UInt32(OUTPUT_ROOM_SPEAKER), UInt32(OUTPUT_COMMUNICATION_SPEAKER),
             UInt32(OUTPUT_LOW_FREQUENCY_EFFECTS_SPEAKER)].contains($0)
        }
        if headphones && speakers { return .unknown }
        if headphones { return .headphones }
        if speakers || transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort {
            return .speaker
        }

        // 蓝牙和 USB 都可以连接耳机或音箱，仅凭传输方式不能判断。
        let labels = [name, model].compactMap { $0 }.joined(separator: " ").lowercased()
        if ["耳机", "耳機", "耳麦", "耳麥", "耳塞", "headphone", "headset", "earphone", "airpods",
            "earpods", "earbud", "buds"].contains(where: labels.contains) { return .headphones }
        if ["扬声器", "揚聲器", "喇叭", "音箱", "音响", "音響", "speaker", "homepod", "soundbar"]
            .contains(where: labels.contains) { return .speaker }
        return .unknown
    }
}

@MainActor
final class PetAudioMonitor {
    private var onChange: (@MainActor (PetAudioOutput) -> Void)?
    private var lastOutput: PetAudioOutput?
    private var changes: AnyCancellable?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress)] = []

    // C 函数在注册、移除时具有稳定的身份。上下文只用于区分实例，回调不解引用指针，
    // 即使通知到达时监视器已释放也安全。硬件查询始终留在主线程。
    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    private static func notification(for id: UInt) -> Notification.Name {
        Notification.Name("inchspace.pet.audio.\(id)")
    }
    private nonisolated static let listener: AudioObjectPropertyListenerProc = { _, _, _, context in
        let id = UInt(bitPattern: context)
        Task { @MainActor in
            NotificationCenter.default.post(name: PetAudioMonitor.notification(for: id), object: nil)
        }
        return noErr
    }

    func start(_ onChange: @escaping @MainActor (PetAudioOutput) -> Void) {
        stop()
        self.onChange = onChange
        changes = NotificationCenter.default.publisher(for: Self.notification(for: UInt(bitPattern: context)))
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    func stop() {
        onChange = nil
        lastOutput = nil
        changes = nil
        removeListeners()
    }

    isolated deinit { stop() }

    private func refresh() {
        guard let onChange else { return }
        // 音频服务重启或唤醒后，旧的对象 ID 和观察者都可能失效。
        removeListeners()
        let system = AudioHardwareSystem.shared
        observe(system, PropertyAddress(kAudioHardwarePropertyDefaultOutputDevice))
        observe(system, PropertyAddress(kAudioHardwarePropertyDevices))
        observe(system, PropertyAddress(kAudioHardwarePropertyServiceRestarted))
        let output = (try? system.defaultOutputDevice).map(read) ?? .unavailable
        guard output != lastOutput else { return }
        lastOutput = output
        onChange(output)
    }

    private func read(_ device: AudioHardwareDevice) -> PetAudioOutput {
        let scope = kAudioObjectPropertyScopeOutput
        let source = PropertyAddress(kAudioDevicePropertyDataSource, scope: scope)
        let jack = PropertyAddress(kAudioDevicePropertyJackIsConnected, scope: scope)
        observe(device, source)
        observe(device, jack)
        observe(device, PropertyAddress(kAudioObjectPropertyName))
        observe(device, PropertyAddress(kAudioDevicePropertyStreams, scope: scope))
        let terminals = ((try? device.streams) ?? []).compactMap { stream -> UInt32? in
            guard (try? stream.direction) == .output else { return nil }
            observe(stream, PropertyAddress(kAudioStreamPropertyTerminalType))
            return try? stream.terminalType
        }

        func value(_ address: AudioObjectPropertyAddress) -> UInt32? {
            guard device.hasProperty(address: address), let data = try? device.propertyData(address: address),
                  data.count == MemoryLayout<UInt32>.size else { return nil }
            return data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        }
        return PetAudioDevice(uid: try? device.uid, name: try? device.name, model: try? device.modelName,
                              transport: try? device.transportType, source: value(source),
                              jackConnected: value(jack).map { $0 != 0 }, terminals: terminals).output
    }

    private func observe(_ object: AudioHardwareObject, _ address: AudioObjectPropertyAddress) {
        var address = address
        // 服务重启等只发送通知的属性可能对 hasProperty 返回 false。
        guard AudioObjectAddPropertyListener(object.id, &address, Self.listener, context) == noErr else { return }
        listeners.append((object.id, address))
    }

    private func removeListeners() {
        for (id, var address) in listeners {
            AudioObjectRemovePropertyListener(id, &address, Self.listener, context)
        }
        listeners.removeAll()
    }
}
