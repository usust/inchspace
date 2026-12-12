import Foundation
import XCTest
@testable import inchspace

final class AppRepairServiceTests: XCTestCase {
    func testInspectFindsQuarantineWhenOnlyBundleRootHasAttribute() throws {
        let appURL = try makeTestApplication()
        defer { try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent()) }
        try setQuarantine(on: appURL)

        let report = try AppRepairService().inspect(appURL)

        XCTAssertTrue(report.hasQuarantine)
        XCTAssertTrue(report.needsRepair)
    }

    func testRepairRemovesQuarantineFromPathContainingSpaces() throws {
        let appURL = try makeTestApplication(name: "Quarantined Test App.app")
        defer { try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent()) }
        try setQuarantine(on: appURL)

        let report = try AppRepairService().repair(appURL)

        XCTAssertFalse(report.hasQuarantine)
        XCTAssertFalse(report.needsRepair)
    }

    func testRemovalResultOnlySucceedsWhenAllChecksPass() {
        for hasQuarantine in [false, true] {
            for structureIsValid in [false, true] {
                for signatureAccepted in [false, true] {
                    for gatekeeperAccepted in [false, true] {
                        let report = AppRepairReport(
                            url: URL(fileURLWithPath: "/Applications/Test.app"),
                            displayName: "Test",
                            bundleIdentifier: nil,
                            version: nil,
                            architectures: [],
                            hasQuarantine: hasQuarantine,
                            signatureAccepted: signatureAccepted,
                            gatekeeperAccepted: gatekeeperAccepted,
                            structureIsValid: structureIsValid,
                            findings: []
                        )
                        let expectedSuccess = !hasQuarantine && structureIsValid
                            && signatureAccepted && gatekeeperAccepted
                        XCTAssertEqual(report.removalPassedValidation, expectedSuccess)
                        XCTAssertEqual(report.removalResultKind, expectedSuccess ? .success : .warning)
                        if hasQuarantine {
                            XCTAssertEqual(report.removalResultTitle, "仍检测到下载隔离属性")
                        } else if expectedSuccess {
                            XCTAssertEqual(report.removalResultTitle, "隔离属性已移除，重新验证通过")
                            XCTAssertTrue(report.removalResultDetail.contains("单独授权"))
                        } else {
                            XCTAssertEqual(report.removalResultTitle, "隔离属性已移除，仍有验证问题")
                            XCTAssertTrue(report.removalResultDetail.contains("不会恢复或授予隐私权限"))
                        }
                    }
                }
            }
        }
    }

    func testBatchRechecksEachSelectedBundleAndSkipsIneligibleReports() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Fixture.app")
        for quarantine in [false, true] {
            for valid in [false, true] {
                let report = AppRepairReport(url: url, displayName: "Fixture", bundleIdentifier: nil, version: nil,
                                             architectures: [], hasQuarantine: quarantine, signatureAccepted: false,
                                             gatekeeperAccepted: false, structureIsValid: valid, findings: [])
                var inspections: [URL] = [], repairs: [URL] = []
                let action = {
                    try AppRepairBatch.reviewAndRepair(url, inspect: { inspections.append($0); return report },
                                                       repair: { repairs.append($0); return report })
                }
                if quarantine && valid {
                    XCTAssertEqual(try action().url, url)
                    XCTAssertEqual(repairs, [url])
                } else {
                    XCTAssertThrowsError(try action()) { XCTAssertTrue($0 is AppBatchSkip) }
                    XCTAssertTrue(repairs.isEmpty)
                }
                XCTAssertEqual(inspections, [url])
            }
        }
    }

    private func makeTestApplication(name: String = "Test App.app") throws -> URL {
        let directoryURL = FileManager.default.temporaryDirectory
            .appending(path: "inchspace-app-repair-\(UUID().uuidString)", directoryHint: .isDirectory)
        let appURL = directoryURL.appending(path: name, directoryHint: .isDirectory)
        let contentsURL = appURL.appending(path: "Contents", directoryHint: .isDirectory)
        let macOSURL = contentsURL.appending(path: "MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let info: [String: Any] = [
            "CFBundleExecutable": "TestExecutable",
            "CFBundleIdentifier": "vip.lylab.inchspace.tests.repair",
            "CFBundleName": "Test App",
            "CFBundleVersion": "1",
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contentsURL.appending(path: "Info.plist"))

        let executableURL = macOSURL.appending(path: "TestExecutable")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: executableURL.path,
            contents: Data("#!/bin/sh\nexit 0\n".utf8),
            attributes: [.posixPermissions: 0o755]
        ))
        return appURL
    }

    private func setQuarantine(on url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        process.arguments = ["-w", "com.apple.quarantine", "0083;test;inchspace;", url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
