import CoreAudio
import DiskArbitration
import IOKit.ps
import XCTest
@testable import inchspace

nonisolated final class PetSystemSignalsTests: XCTestCase {
    func testBatteryTransitionsIgnorePeripheralsAndDoNotRepeat() throws {
        func battery(_ level: Int, ac: Bool = false, charging: Bool = false, full: Bool = false) throws -> PetBatteryReading {
            try XCTUnwrap(PetBatteryReading([
                kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSCurrentCapacityKey: level, kIOPSMaxCapacityKey: 200,
                kIOPSPowerSourceStateKey: ac ? kIOPSACPowerValue : kIOPSBatteryPowerValue,
                kIOPSIsChargingKey: charging, kIOPSIsChargedKey: full
            ]))
        }
        XCTAssertNil(PetBatteryReading([kIOPSTypeKey: kIOPSUPSType, kIOPSCurrentCapacityKey: 1,
                                        kIOPSMaxCapacityKey: 100, kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue]))
        var state = PetSystemSignals()
        XCTAssertFalse(state.changedBattery(try battery(42)))
        XCTAssertTrue(state.changedBattery(try battery(40)))
        XCTAssertEqual(state.battery, .low)
        XCTAssertFalse(state.changedBattery(try battery(35)))
        XCTAssertTrue(state.changedBattery(try battery(35, ac: true, charging: true)))
        XCTAssertEqual(state.battery, .charging)
        XCTAssertFalse(state.changedBattery(try battery(160, ac: true)))
        XCTAssertEqual(state.battery, .normal)
        XCTAssertTrue(state.changedBattery(try battery(197, ac: true, full: true)))
        XCTAssertEqual(state.battery, .full)
        XCTAssertFalse(state.changedBattery(try battery(200, ac: true)))
    }

    func testDiskThresholdHasRecoveryMargin() {
        var state = PetSystemSignals()
        XCTAssertFalse(state.changedDisk(free: 10_000_000_000))
        XCTAssertTrue(state.changedDisk(free: 9_999_999_999))
        XCTAssertFalse(state.changedDisk(free: 10_800_000_000))
        XCTAssertFalse(state.changedDisk(free: 9_000_000_000))
        XCTAssertFalse(state.changedDisk(free: 12_000_000_000))
        XCTAssertFalse(state.diskLow)
        XCTAssertTrue(state.changedDisk(free: 8_000_000_000))
    }

    func testMountRequiresAnExternalPhysicalDeviceAndRevalidatesItsIdentity() throws {
        let url = URL(filePath: "/Volumes/TestDisk", directoryHint: .isDirectory)
        var data: [String: Any] = [
            kDADiskDescriptionVolumePathKey as String: url,
            kDADiskDescriptionDeviceProtocolKey as String: "USB",
            kDADiskDescriptionDeviceInternalKey as String: false,
            kDADiskDescriptionMediaBSDNameKey as String: "disk50s1"
        ]
        let mounted = try XCTUnwrap(PetSystemVolume(url: url, properties: data, mediaID: 40))
        XCTAssertEqual(mounted.name, "TestDisk")
        XCTAssertNotEqual(mounted, PetSystemVolume(url: url, properties: data, mediaID: 41))
        data[kDADiskDescriptionDeviceInternalKey as String] = true
        XCTAssertNil(PetSystemVolume(url: url, properties: data, mediaID: 40))
        data[kDADiskDescriptionDeviceInternalKey as String] = false
        data[kDADiskDescriptionDeviceProtocolKey as String] = "Disk Image"
        XCTAssertNil(PetSystemVolume(url: url, properties: data, mediaID: 40))
        data[kDADiskDescriptionDeviceProtocolKey as String] = "USB"
        data[kDADiskDescriptionVolumePathKey as String] = URL(filePath: "/", directoryHint: .isDirectory)
        XCTAssertNil(PetSystemVolume(url: url, properties: data, mediaID: 40))
    }

    func testWifiAndInputChangesAreEdgeTriggered() {
        var state = PetSystemSignals()
        XCTAssertFalse(state.disconnectedWifi(connected: false))
        XCTAssertFalse(state.disconnectedWifi(connected: true))
        XCTAssertTrue(state.disconnectedWifi(connected: false))
        XCTAssertFalse(state.disconnectedWifi(connected: false))
        XCTAssertFalse(state.changedInput(false))
        XCTAssertTrue(state.changedInput(true))
        XCTAssertFalse(state.changedInput(true))
        XCTAssertTrue(state.changedInput(false))
    }

    func testBluetoothHeadphoneRouteIgnoresOrdinarySpeakersAndWiredHeadsets() {
        let headphones = PetAudioOutput(uid: "bt", name: "Headphones", kind: .headphones)
        let speaker = PetAudioOutput(uid: "speaker", name: "Speaker", kind: .speaker)
        var state = PetSystemSignals()
        XCTAssertFalse(state.changedHeadphones(speaker, transport: kAudioDeviceTransportTypeBluetooth))
        XCTAssertFalse(state.changedHeadphones(headphones, transport: kAudioDeviceTransportTypeUSB))
        XCTAssertTrue(state.changedHeadphones(headphones, transport: kAudioDeviceTransportTypeBluetoothLE))
        XCTAssertFalse(state.changedHeadphones(headphones, transport: kAudioDeviceTransportTypeBluetooth))
        XCTAssertTrue(state.changedHeadphones(speaker, transport: kAudioDeviceTransportTypeBluetooth))
        XCTAssertNil(state.headphone)
    }

    func testDisplayNamesMayBeIdenticalAndRenamesAreNotConnections() {
        var state = PetSystemSignals()
        XCTAssertEqual(state.changedDisplays([1: "A"]).added, [])
        XCTAssertEqual(state.changedDisplays([1: "B"]).added, [])
        XCTAssertEqual(state.changedDisplays([1: "B", 2: "B"]).added, ["B"])
        XCTAssertEqual(state.changedDisplays([2: "B"]).removed, ["B"])
    }

    func testFiveMinutesIdleResetsTheContinuousWorkPeriod() {
        var state = PetSystemSignals()
        XCTAssertFalse(state.shouldRest(uptime: 0, idle: 0, minutes: 30))
        XCTAssertFalse(state.shouldRest(uptime: 1799, idle: 300, minutes: 30))
        XCTAssertFalse(state.shouldRest(uptime: 1800, idle: 0, minutes: 30))
        XCTAssertFalse(state.shouldRest(uptime: 3599, idle: 0, minutes: 30))
        XCTAssertTrue(state.shouldRest(uptime: 3600, idle: 0, minutes: 30))
        XCTAssertFalse(state.shouldRest(uptime: 3630, idle: 0, minutes: 30))
    }
}
