import CoreAudio
import IOKit.audio
import XCTest
@testable import inchspace

nonisolated final class PetAudioOutputTests: XCTestCase {
    func testSharedBuiltInDeviceTracksTheSelectedPortAndKeepsOverridesSeparate() {
        var device = PetAudioDevice(uid: "built-in", name: "Internal Speakers",
                                    transport: kAudioDeviceTransportTypeBuiltIn,
                                    source: UInt32(kIOAudioSelectorControlSelectionValueInternalSpeaker),
                                    terminals: [kAudioStreamTerminalTypeSpeaker])
        let speakers = device.output
        XCTAssertEqual(speakers.kind, .speaker)
        device.source = UInt32(kIOAudioSelectorControlSelectionValueHeadphones)
        let headphones = device.output
        XCTAssertEqual(headphones.kind, .headphones)
        XCTAssertNotEqual(headphones.uid, speakers.uid)
        device.name = "有线耳机"
        XCTAssertEqual(device.output.uid, headphones.uid)
        device.source = UInt32(kIOAudioSelectorControlSelectionValueInternalSpeaker)
        XCTAssertEqual(device.output.uid, speakers.uid)
    }

    func testJackIsPartOfTheRouteWhenTheDriverHasNoSourceSelector() {
        var device = PetAudioDevice(uid: "usb", transport: kAudioDeviceTransportTypeUSB, jackConnected: false)
        let disconnected = device.output
        device.jackConnected = true
        XCTAssertNotEqual(device.output.uid, disconnected.uid)
        device.uid = nil
        XCTAssertNil(device.output.uid)
    }

    func testCoreAudioAndNumericDriverTerminalsTakePriorityOverNames() {
        for terminal in [kAudioStreamTerminalTypeHeadphones, UInt32(OUTPUT_HEADPHONES), UInt32(BIDIRECTIONAL_HEADSET)] {
            XCTAssertEqual(PetAudioDevice(name: "Speaker", terminals: [terminal]).output.kind, .headphones)
        }
        for terminal in [kAudioStreamTerminalTypeSpeaker, UInt32(OUTPUT_SPEAKER), UInt32(OUTPUT_ROOM_SPEAKER)] {
            XCTAssertEqual(PetAudioDevice(name: "Headphones", terminals: [terminal]).output.kind, .speaker)
        }
        let mixed = PetAudioDevice(terminals: [kAudioStreamTerminalTypeSpeaker, kAudioStreamTerminalTypeHeadphones])
        XCTAssertEqual(mixed.output.kind, .unknown)
    }

    func testBluetoothNamesAreFallbacksAndTransportAloneIsInconclusive() {
        let bluetooth = kAudioDeviceTransportTypeBluetooth
        for name in ["AirPods Pro", "小米蓝牙耳机", "Galaxy Buds", "Wireless HEADSET"] {
            XCTAssertEqual(PetAudioDevice(name: name, transport: bluetooth).output.kind, .headphones)
        }
        for name in ["Kitchen Speaker", "蓝牙音箱", "小音響", "HomePod mini"] {
            XCTAssertEqual(PetAudioDevice(name: name, transport: bluetooth).output.kind, .speaker)
        }
        let renamed = PetAudioDevice(uid: "id", name: "工作用", model: "AirPods Max", transport: bluetooth)
        XCTAssertEqual(renamed.output, PetAudioOutput(uid: "id", name: "工作用", kind: .headphones))
        XCTAssertEqual(PetAudioDevice(name: "BT-01", transport: bluetooth).output.kind, .unknown)
    }

    func testExternalDisplaysAndAmbiguousDevices() {
        for transport in [kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort] {
            XCTAssertEqual(PetAudioDevice(transport: transport).output.kind, .speaker)
        }
        for transport in [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate] {
            let device = PetAudioDevice(name: "Virtual Speaker", transport: transport, terminals: [kAudioStreamTerminalTypeSpeaker])
            XCTAssertEqual(device.output.kind, .unknown)
        }
        XCTAssertEqual(PetAudioDevice(terminals: [kAudioStreamTerminalTypeLine]).output.kind, .unknown)
        XCTAssertEqual(PetAudioOutput.unavailable.kind, .unknown)
        XCTAssertNil(PetAudioOutput.unavailable.uid)
    }

    @MainActor
    func testMonitorReportsImmediatelyAndReleasesOldHandlers() {
        let monitor = PetAudioMonitor()
        var readings: [PetAudioOutput] = []
        weak var previous: NSObject?
        do {
            let token = NSObject()
            previous = token
            monitor.start { [token] in
                _ = token
                readings.append($0)
            }
        }
        XCTAssertEqual(readings.count, 1)
        XCTAssertNotNil(previous)
        monitor.start { readings.append($0) }
        XCTAssertNil(previous)
        XCTAssertEqual(readings.count, 2)
        XCTAssertFalse(readings.contains { $0.name.isEmpty })
        monitor.stop()
        monitor.stop()
    }
}
