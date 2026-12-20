import AppKit
import Combine
import CoreAudio
import CoreMediaIO

/// Observe active input flags only. No capture session, audio tap, process names or media data.
@MainActor
final class PetSystemActivity {
    private let camera: Bool
    private let update: (Bool?) -> Void
    private var observations: AnyCancellable?
    private var audio: [(AudioObjectID, AudioObjectPropertyAddress)] = []
    private var video: [(CMIOObjectID, CMIOObjectPropertyAddress)] = []

    init(camera: Bool, update: @escaping (Bool?) -> Void) {
        self.camera = camera
        self.update = update
    }

    // Callbacks may outlive a registration. Use the context only as a routing key.
    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    private nonisolated static func name(_ id: UInt) -> Notification.Name {
        Notification.Name("inchspace.pet.input.\(id)")
    }
    private nonisolated static func signal(_ pointer: UnsafeMutableRawPointer?) -> OSStatus {
        let key = name(UInt(bitPattern: pointer))
        Task { @MainActor in NotificationCenter.default.post(name: key, object: nil) }
        return noErr
    }
    private nonisolated static let audioListener: AudioObjectPropertyListenerProc = { _, _, _, key in signal(key) }
    private nonisolated static let videoListener: CMIOObjectPropertyListenerProc = { _, _, _, key in signal(key) }

    func start() {
        observations = NotificationCenter.default.publisher(for: Self.name(UInt(bitPattern: context)))
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
            .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    func stop() {
        observations = nil
        detach()
    }

    isolated deinit { stop() }

    private func detach() {
        for (id, var address) in audio { AudioObjectRemovePropertyListener(id, &address, Self.audioListener, context) }
        for (id, var address) in video { CMIOObjectRemovePropertyListener(id, &address, Self.videoListener, context) }
        audio.removeAll()
        video.removeAll()
    }

    private func refresh() {
        guard observations != nil else { return }
        detach()
        update(camera ? cameraActive() : microphoneActive())
    }

    private func observe(_ object: AudioHardwareObject, _ selector: UInt32) {
        var address = PropertyAddress(selector)
        if AudioObjectAddPropertyListener(object.id, &address, Self.audioListener, context) == noErr {
            audio.append((object.id, address))
        }
    }

    private func microphoneActive() -> Bool? {
        let system = AudioHardwareSystem.shared
        observe(system, kAudioHardwarePropertyProcessObjectList)
        observe(system, kAudioHardwarePropertyServiceRestarted)
        guard let processes = try? system.processes else { return nil }
        for process in processes { observe(process, kAudioProcessPropertyIsRunningInput) }
        return processes.contains { process in
            // A duplex device can be busy playing music with its microphone idle.
            guard (try? process.isRunningInput) == true else { return false }
            let address = PropertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
            guard let data = try? process.propertyData(address: address) else { return true }
            return data.withUnsafeBytes { buffer in
                let width = MemoryLayout<AudioObjectID>.stride
                return (0..<(buffer.count / width)).contains { index in
                    let id = buffer.loadUnaligned(fromByteOffset: index * width, as: AudioObjectID.self)
                    let transport = try? AudioHardwareDevice(id: id).transportType
                    return transport != kAudioDeviceTransportTypeVirtual && transport != kAudioDeviceTransportTypeAggregate
                }
            }
        }
    }

    private func videoAddress(_ selector: UInt32, id: CMIOObjectID) -> CMIOObjectPropertyAddress {
        var address = CMIOObjectPropertyAddress(mSelector: selector, mScope: UInt32(kCMIOObjectPropertyScopeGlobal),
                                                mElement: UInt32(kCMIOObjectPropertyElementMain))
        if CMIOObjectAddPropertyListener(id, &address, Self.videoListener, context) == noErr {
            video.append((id, address))
        }
        return address
    }

    private func cameraActive() -> Bool? {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var address = videoAddress(UInt32(kCMIOHardwarePropertyDevices), id: system)
        var size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        let stride = MemoryLayout<CMIOObjectID>.stride
        guard size > 0 else { return false }
        guard Int(size).isMultiple(of: stride) else { return nil }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / stride)
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &devices) == noErr else { return nil }
        var active = false
        for device in devices.prefix(Int(used) / stride) {
            var input = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIODevicePropertyStreams),
                                                  mScope: UInt32(kCMIODevicePropertyScopeInput),
                                                  mElement: UInt32(kCMIOObjectPropertyElementMain))
            guard CMIOObjectGetPropertyDataSize(device, &input, 0, nil, &size) == noErr, size > 0 else { continue }
            var status = videoAddress(UInt32(kCMIODevicePropertyDeviceIsRunningSomewhere), id: device)
            var value: UInt32 = 0
            if CMIOObjectGetPropertyData(device, &status, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value) == noErr,
               value != 0 { active = true }
        }
        return active
    }
}
