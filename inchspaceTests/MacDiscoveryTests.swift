import Foundation
import XCTest
@testable import inchspace

@MainActor
final class MacDiscoveryTests: XCTestCase {
    // Drive the delegates ourselves. Neither fake calls a system browse or resolve operation.
    private final class Browser: NetServiceBrowser {
        var type = ""
        var domain = ""
        var stopped = false

        override func searchForServices(ofType type: String, inDomain domain: String) {
            self.type = type
            self.domain = domain
        }
        override func stop() { stopped = true }
    }

    private final class Service: NetService {
        var target: String?
        var timeout: TimeInterval?
        var stopped = false

        override var hostName: String? { target }
        override func resolve(withTimeout timeout: TimeInterval) { self.timeout = timeout }
        override func stop() { stopped = true }
    }

    private var browsers: [Browser] = []

    private func makeDiscovery(duration: Duration = .seconds(12)) -> MacDiscovery {
        MacDiscovery(duration: duration) { [unowned self] in
            let browser = Browser()
            browsers.append(browser)
            return browser
        }
    }

    private func service(_ name: String, _ host: String? = "work.local.", _ type: String = "_smb._tcp.",
                         _ port: Int32 = 445, domain: String = "local.") -> Service {
        let service = Service(domain: domain, type: type, name: name, port: port)
        service.target = host
        return service
    }

    func testOnlyLocalServicesOnStandardPortsMergeByResolvedHost() throws {
        let discovery = makeDiscovery()
        XCTAssertTrue(browsers.isEmpty)
        discovery.start(localHost: "MY.local")
        defer { discovery.stop() }
        XCTAssertEqual(browsers.map(\.type).sorted(), ["_rfb._tcp.", "_smb._tcp.", "_ssh._tcp."])
        XCTAssertTrue(browsers.allSatisfy { $0.domain == "local." })
        let smb = try XCTUnwrap(browsers.first { $0.type == "_smb._tcp." })
        for invalid in [service("work.local", nil), service("self", "my.local."), service("other", "work.example"),
                        service("wrong-port", "demo.local.", "_smb._tcp.", 1445), service("wrong-domain", domain: "example."),
                        service("wrong-browser", "demo.local.", "_ssh._tcp.", 22)] {
            discovery.netServiceBrowser(smb, didFind: invalid, moreComing: false)
            discovery.netServiceDidResolveAddress(invalid)
        }
        XCTAssertTrue(discovery.results.isEmpty)
        let files = service("  书房 Mac  ", "WORK.local.")
        let login = service("user@example", "work.local", "_ssh._tcp.", 22)
        let screen = service("test\u{202E}txt", "Work.Local.", "_rfb._tcp.", 5900)
        for item in [screen, login, files] {
            let browser = try XCTUnwrap(browsers.first { $0.type == item.type })
            discovery.netServiceBrowser(browser, didFind: item, moreComing: false)
            discovery.netServiceDidResolveAddress(item)
        }
        XCTAssertEqual(discovery.results.map(\.host), ["work.local"])
        XCTAssertEqual(discovery.results.first?.name, "书房 Mac")
        XCTAssertEqual(discovery.results.first?.serviceSummary, "文件共享 · 远程登录 · 屏幕共享")
        discovery.netServiceBrowser(smb, didRemove: files, moreComing: false)
        XCTAssertEqual(discovery.results.first?.name, "work.local")
        XCTAssertEqual(discovery.results.first?.serviceSummary, "远程登录 · 屏幕共享")
    }

    func testBoundedQueueAndRestartIgnoreOldCallbacks() throws {
        let discovery = makeDiscovery()
        discovery.start(localHost: nil)
        let smb = try XCTUnwrap(browsers.first { $0.type == "_smb._tcp." })
        let items = (0..<80).map { service("Share \($0)") }
        for item in items { discovery.netServiceBrowser(smb, didFind: item, moreComing: true) }
        XCTAssertEqual(items.filter { $0.timeout == 3 }.count, 8)
        for item in items.prefix(63) { discovery.netService(item, didNotResolve: [:]) }
        XCTAssertEqual(items.filter { $0.timeout != nil }.count, 64)
        let late = items[63]
        discovery.start(localHost: nil)
        XCTAssertTrue(smb.stopped && late.stopped)
        let replacement = service(late.name, "different.local")
        let current = try XCTUnwrap(browsers.last { $0.type == smb.type })
        discovery.netServiceBrowser(current, didFind: replacement, moreComing: false)
        discovery.netServiceBrowser(smb, didRemove: late, moreComing: false)
        discovery.netServiceDidResolveAddress(late)
        XCTAssertTrue(discovery.results.isEmpty)
        discovery.netServiceDidResolveAddress(replacement)
        XCTAssertEqual(discovery.results.first?.host, "different.local")
        discovery.stop()
        XCTAssertTrue(browsers.allSatisfy(\.stopped))
        XCTAssertFalse(discovery.searching)
        XCTAssertTrue(discovery.results.isEmpty)
        XCTAssertNil(discovery.message)
    }

    func testDeadlineKeepsSnapshotUntilDismissedAndReportsEmptySearch() async throws {
        let discovery = makeDiscovery(duration: .zero)
        for includeResult in [true, false] {
            discovery.start(localHost: nil)
            if includeResult {
                let smb = try XCTUnwrap(browsers.first { $0.type == "_smb._tcp." })
                let found = service("Book")
                discovery.netServiceBrowser(smb, didFind: found, moreComing: false)
                discovery.netServiceDidResolveAddress(found)
            }
            let deadline = ContinuousClock.now + .seconds(1)
            while discovery.searching, ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertFalse(discovery.searching)
            XCTAssertTrue(browsers.allSatisfy(\.stopped))
            XCTAssertEqual(discovery.results.count, includeResult ? 1 : 0)
            XCTAssertEqual(discovery.message == nil, includeResult)
            discovery.stop()
            XCTAssertTrue(discovery.results.isEmpty)
            XCTAssertNil(discovery.message)
        }
    }
}
