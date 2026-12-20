import CoreAudio
import DiskArbitration
import Foundation
import IOKit
import IOKit.ps

nonisolated struct PetBatteryReading {
    enum State { case low, charging, full, normal }
    let percent: Int
    let onBattery: Bool
    let state: State

    init?(_ properties: [String: Any]) {
        guard properties[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let current = properties[kIOPSCurrentCapacityKey] as? Int, current >= 0,
              let maximum = properties[kIOPSMaxCapacityKey] as? Int, maximum > 0,
              let source = properties[kIOPSPowerSourceStateKey] as? String else { return nil }
        onBattery = source == kIOPSBatteryPowerValue
        percent = Int(min(100, (100 * Double(current) / Double(maximum)).rounded()))
        if source == kIOPSBatteryPowerValue && percent <= 20 { state = .low }
        else if source == kIOPSACPowerValue && (properties[kIOPSIsChargedKey] as? Bool == true || percent == 100) {
            state = .full
        } else if properties[kIOPSIsChargingKey] as? Bool == true { state = .charging }
        else { state = .normal }
    }

    static func read() -> Self? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let values = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
            else { continue }
            if let reading = Self(values) { return reading }
        }
        return nil
    }
}

/// Read only the mounted device description. No volume contents are enumerated.
nonisolated struct PetSystemVolume: Equatable {
    let url: URL
    let device: String
    let name: String
    let mediaID: UInt64

    init?(url: URL, properties: [String: Any], mediaID: UInt64) {
        guard url.isFileURL, url.path != "/",
              let mounted = properties[kDADiskDescriptionVolumePathKey as String] as? URL,
              mounted.standardizedFileURL.path == url.standardizedFileURL.path,
              properties[kDADiskDescriptionDeviceInternalKey as String] as? Bool != true,
              let transport = properties[kDADiskDescriptionDeviceProtocolKey as String] as? String,
              transport == "USB" || transport == "Thunderbolt" || transport == "Secure Digital",
              let bsd = properties[kDADiskDescriptionMediaBSDNameKey as String] as? String, !bsd.isEmpty
        else { return nil }
        self.url = url.standardizedFileURL
        device = bsd
        name = properties[kDADiskDescriptionVolumeNameKey as String] as? String ?? url.lastPathComponent
        self.mediaID = mediaID
    }

    static func read(_ url: URL) -> Self? {
        guard let session = DASessionCreate(nil), let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL),
              let properties = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        // Paths and BSD device names can be reused immediately after a disk is unplugged.
        let media = DADiskCopyIOMedia(disk)
        guard media != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(media) }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS else { return nil }
        return Self(url: url, properties: properties, mediaID: id)
    }
}

nonisolated struct PetSystemSignals {
    private(set) var onBattery: Bool?
    private var wifiLost: TimeInterval?
    private(set) var battery: PetBatteryReading.State?
    private(set) var diskLow = false
    private(set) var wifi: Bool?
    private(set) var headphone: PetAudioOutput?
    private(set) var displays: [UInt32: String]?
    private(set) var inUse = false
    private var routeObserved = false
    private var workingSince: TimeInterval?

    mutating func unplugged(_ reading: PetBatteryReading) -> Bool {
        defer { onBattery = reading.onBattery }
        return onBattery == false && reading.onBattery
    }

    mutating func wifiRecovered(connected: Bool, uptime: TimeInterval) -> Bool {
        defer { wifi = connected }
        if !connected {
            if wifiLost == nil { wifiLost = uptime }
            return false
        }
        defer { wifiLost = nil }
        guard let wifiLost else { return false }
        return uptime - wifiLost >= 3
    }

    mutating func changedBattery(_ reading: PetBatteryReading) -> Bool {
        defer { battery = reading.state }
        return reading.state != .normal && battery != reading.state && (battery != nil || reading.state == .low)
    }

    mutating func changedDisk(free: Int64) -> Bool {
        // Hysteresis prevents repeated alerts when caches fluctuate near the threshold.
        if free >= 12_000_000_000 { diskLow = false }
        guard !diskLow, free >= 0, free < 10_000_000_000 else { return false }
        diskLow = true
        return true
    }

    mutating func disconnectedWifi(connected: Bool) -> Bool {
        defer { wifi = connected }
        return wifi == true && !connected
    }

    mutating func changedHeadphones(_ output: PetAudioOutput, transport: UInt32?) -> Bool {
        let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        let next = bluetooth && output.kind == .headphones ? output : nil
        defer { headphone = next; routeObserved = true }
        return routeObserved && (next?.uid ?? next?.name) != (headphone?.uid ?? headphone?.name)
    }

    mutating func changedInput(_ active: Bool) -> Bool {
        defer { inUse = active }
        return active != inUse
    }

    mutating func changedDisplays(_ current: [UInt32: String]) -> (added: [String], removed: [String]) {
        defer { displays = current }
        guard let displays else { return ([], []) }
        return (current.filter { displays[$0.key] == nil }.values.sorted(),
                displays.filter { current[$0.key] == nil }.values.sorted())
    }

    mutating func shouldRest(uptime: TimeInterval, idle: TimeInterval, minutes: Int) -> Bool {
        guard idle < 300 else { workingSince = nil; return false }
        guard let start = workingSince else { workingSince = uptime; return false }
        guard uptime - start >= Double(minutes) * 60 else { return false }
        workingSince = uptime
        return true
    }
}
