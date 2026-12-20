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
        #expect(result.commands(from: nil).contains("-c sleep 0 displaysleep 17"))
    }

    @Test func screenSaverUsesHostSecondsAndDistinguishesDefaultFromNever() throws {
        let preferences = ScreenSaverPreferences(domain: "vip.lylab.inchspace.tests.saver.\(UUID())")
        let domain = preferences.domain as CFString
        let key = "idleTime" as CFString
        defer {
            CFPreferencesSetValue(key, nil, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            CFPreferencesSetValue(key, nil, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            CFPreferencesAppSynchronize(domain)
        }
        #expect(preferences.load().label == "系统默认")
        CFPreferencesSetValue(key, 90 as NSNumber, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesAppSynchronize(domain)
        let initial = SleepConfiguration(screenSaver: preferences.load())
        #expect(initial.screenSaver.inheritedSeconds == 90)
        #expect(initial.screenSaver.seconds == nil)

        var requested = initial
        requested.screenSaver.seconds = 300
        #expect(requested.commands(from: initial) == "defaults -currentHost write com.apple.screensaver idleTime -int 300")
        try requested.apply(from: initial, preferences: preferences) { _, _ in
            Issue.record("只改屏保不应调用管理员命令")
            return (1, "")
        }
        #expect(CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? Int == 300)
        #expect(preferences.load().label == "5 分钟")
        try preferences.save(0)
        #expect(preferences.load().label == "永不")
        #expect(initial.commands(from: requested) == "defaults -currentHost delete com.apple.screensaver idleTime")
        try preferences.save(nil)
        #expect(preferences.load().seconds == nil)
        #expect(preferences.load().inheritedSeconds == 90)
    }

    @Test func powerChangesOnlyApplyRequestedValuesAndCancellationLeavesScreenSaverAlone() throws {
        let preferences = ScreenSaverPreferences(domain: "vip.lylab.inchspace.tests.saver.\(UUID())")
        defer { try? preferences.save(nil) }
        try preferences.save(90)
        let current = SleepConfiguration(screenSaver: preferences.load())
        #expect(current.screenSaver.label == "1 分钟 30 秒")
        #expect(current.commands(from: current).isEmpty)
        var requested = current
        requested.powerDisplay = 15
        #expect(requested.commands(from: current) == "sudo pmset -c displaysleep 15\npmset -g custom")
        try preferences.save(120)
        try requested.apply(from: current, preferences: preferences) { _, arguments in
            #expect(arguments.last == "do shell script \"/usr/bin/pmset -c displaysleep 15\" with administrator privileges")
            return (0, "")
        }
        #expect(preferences.load().seconds == 120)

        requested.screenSaver.seconds = 0
        #expect(throws: SystemToolError.self) {
            try requested.apply(from: current, preferences: preferences) { _, _ in (1, "-128") }
        }
        #expect(preferences.load().seconds == 120)
        requested.screenSaver.seconds = -1
        #expect(throws: SystemToolError.self) {
            try requested.apply(from: current, preferences: preferences) { _, _ in
                Issue.record("屏保时间不合法时不应请求授权")
                return (0, "")
            }
        }
        #expect(preferences.load().seconds == 120)
    }

    @Test func warnsWhenDisplaySleepDoesNotLeaveTimeForScreenSaver() {
        var settings = SleepConfiguration(batteryDisplay: 2, powerDisplay: 0)
        settings.screenSaver.seconds = 119
        #expect(settings.screenSaverWarning == nil)
        settings.screenSaver.seconds = 120
        #expect(settings.screenSaverWarning?.contains("电池供电") == true)
        #expect(settings.screenSaverWarning?.contains("接通电源") == false)
        settings.screenSaver.seconds = 0
        #expect(settings.screenSaverWarning == nil)
        var desktop = SleepConfiguration.parse("AC Power:\n sleep 0\n displaysleep 10")
        desktop.screenSaver.seconds = 300
        #expect(desktop.screenSaverWarning == nil)
        #expect(!desktop.commands(from: nil).contains("pmset -b"))
    }

    @Test func retryKeepsOnlyPendingEditableChanges() {
        let original = SleepConfiguration(screenSaver: ScreenSaverDelay(seconds: 300))
        var requested = original
        requested.powerDisplay = 15
        requested.screenSaver.seconds = 60
        var actual = original
        actual.powerDisplay = 15
        actual.batterySleep = 20
        let retry = actual.keepingEdits(from: original, to: requested)
        #expect(retry.commands(from: actual) == "defaults -currentHost write com.apple.screensaver idleTime -int 60")
        actual.screenSaver = ScreenSaverDelay(access: .unavailable)
        #expect(actual.keepingEdits(from: original, to: requested).commands(from: actual).isEmpty)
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
        #expect(throws: SystemToolError.self) { try settings.apply(from: SleepConfiguration()) }
    }

    @Test func refusesToTerminateOwnProcess() {
        let entry = OccupiedPort(pid: ProcessInfo.processInfo.processIdentifier, process: "inchspace", transport: "TCP", address: "*:8080")
        #expect(throws: SystemToolError.self) { try PortService.terminate(entry) }
    }
}
