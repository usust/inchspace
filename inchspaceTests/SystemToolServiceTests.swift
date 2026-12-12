import Foundation
import Testing
@testable import inchspace

struct SystemToolServiceTests {
    @Test func readsPowerSourcesAndAnnotatedSleepValues() {
        let result = SleepConfiguration.parse("""
        Battery Power:
         sleep 30 (sleep prevented by powerd)
         displaysleep 5
        AC Power:
         sleep 0
         displaysleep 17
        """)
        #expect(result.batterySleep == 30)
        #expect(result.batteryDisplay == 5)
        #expect(result.powerSleep == 0)
        #expect(result.powerDisplay == 17)
        #expect(result.commands.contains("-c sleep 0 displaysleep 17"))
    }

    @Test func parsesIPv6AndDeduplicatesDescriptors() {
        let result = PortService.parse("""
        p123
        cExample App
        f10
        PTCP
        n*:8080
        f11
        PTCP
        n*:8080
        f12
        PUDP
        n[::1]:5353
        p456
        cclient
        f7
        PTCP
        n127.0.0.1:1234->127.0.0.1:8080
        """)
        #expect(result.count == 2)
        #expect(result.first?.port == "5353")
        #expect(result.last?.pid == 123)
        #expect(result.last?.process == "Example App")
        #expect(result.last?.transport == "TCP")
    }

    @Test func groupsTerminationByPIDButConfirmsAllItsPorts() {
        let web = OccupiedPort(pid: 111, process: "Web", transport: "TCP", address: "*:8080")
        let tls = OccupiedPort(pid: 111, process: "Web", transport: "TCP", address: "*:8443")
        let ipv6 = OccupiedPort(pid: 111, process: "Web", transport: "TCP", address: "[::1]:8080")
        let dns = OccupiedPort(pid: 222, process: "DNS", transport: "UDP", address: "127.0.0.1:5353")
        let targets = PortProcessTarget.targets(for: [ipv6, dns, web], all: [web, tls, dns, ipv6])
        #expect(targets.map(\.id) == [111, 222])
        #expect(targets.first?.port == ipv6)
        #expect(targets.first?.name == "Web（PID 111，2 个端口）")
        #expect(Set(targets.first?.occupied ?? []) == [web, tls, ipv6])
    }

    @Test func rejectsInvalidSleepTimesBeforeAuthorization() {
        var settings = SleepConfiguration()
        settings.batterySleep = -1
        #expect(throws: SystemToolError.self) { try settings.apply() }
    }

    @Test func refusesToTerminateOwnProcess() {
        let entry = OccupiedPort(pid: ProcessInfo.processInfo.processIdentifier, process: "inchspace", transport: "TCP", address: "*:8080")
        #expect(throws: SystemToolError.self) { try PortService.terminate(entry) }
    }
}
