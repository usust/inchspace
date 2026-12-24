import Darwin
import Foundation
import Network
import XCTest
@testable import inchspace

nonisolated final class NetworkHealthProbeTests: XCTestCase {
    func testOnlySingleLANAddressesAreEligibleForEcho() {
        for address in ["10.12.4.1", "172.16.1.2", "172.31.8.4", "192.168.0.1", "169.254.12.1", "fdab::1", "fe80::1"] {
            XCTAssertTrue(NetworkHealthProbe.validLocalAddress(address), address)
        }
        for address in ["", "-n", "localhost", "127.0.0.1", "::1", "0.0.0.0", "::", "8.8.8.8", "172.15.0.1",
                        "172.32.0.1", "2001:db8::1", "ff02::1", "fe80::1%en0", "192.168.1.255", "192.168.1.1/24",
                        "192.168.1", "192.168.1.1\0x", "192.168.1.1\n", "192.168.1.1:80", "10.0.0.1 10.0.0.2"] {
            XCTAssertFalse(NetworkHealthProbe.validLocalAddress(address), address)
        }
    }

    func testGatewayRequiresOnePhysicalDefaultRouteAndKnownLocalAddress() {
        let types: [String: NWInterface.InterfaceType] = ["en0": .wifi, "en1": .wiredEthernet, "utun3": .other]
        func gateway(_ devices: [String], v4: String? = "192.168.1.1", v6: String? = nil) -> String? {
            NetworkHealthPath.localGateway(devices: devices, types: types, ipv4: v4, ipv6: v6)
        }
        XCTAssertEqual(gateway(["en0"], v6: "fe80::1%en0"), "192.168.1.1")
        XCTAssertEqual(gateway(["en1"], v4: nil, v6: "fe80::1%en1"), "fe80::1")
        XCTAssertNil(gateway(["en0"], v4: nil, v6: "fe80::1%en1"))
        XCTAssertNil(gateway(["en0"], v4: "203.0.113.1"))
        for ambiguous in [[], ["en0", "en1"], ["utun3", "en0"], ["utun3"], ["unknown"]] {
            XCTAssertNil(gateway(ambiguous))
        }
    }

    func testPathUsesOnlyPrimaryInterfaceAndFollowsWiredHandoff() {
        let types: [String: NWInterface.InterfaceType] = ["en0": .wifi, "en1": .wiredEthernet]
        var values: [String: [String: Any]] = [
            "State:/Network/Global/IPv4": ["PrimaryInterface": "en0", "Router": "192.168.1.1"],
            "State:/Network/Global/DNS": ["ServerAddresses": ["192.168.1.2"]],
            "State:/Network/Interface/en0/IPv4": ["Addresses": ["192.168.1.5"]],
            "State:/Network/Interface/en1/IPv4": ["Addresses": ["10.0.0.3"]],
            "State:/Network/Interface/en1/IPv6": ["Addresses": ["fd00::2"]]
        ]
        let wireless = NetworkHealthPath.snapshot(connected: true, types: types, values: values)
        XCTAssertEqual(wireless.interface, "Wi-Fi")
        XCTAssertEqual(wireless.ipv4, ["192.168.1.5"])
        XCTAssertEqual(wireless.ipv6, [])
        XCTAssertEqual(wireless.gateway, "192.168.1.1")
        XCTAssertEqual(wireless.dns, ["192.168.1.2"])
        values["State:/Network/Global/IPv4"] = ["PrimaryInterface": "en1", "Router": "10.0.0.1"]
        let wired = NetworkHealthPath.snapshot(connected: true, types: types, values: values)
        XCTAssertTrue(wired.connected)
        XCTAssertEqual(wired.interface, "以太网")
        XCTAssertEqual(wired.device, "en1")
        XCTAssertEqual(wired.ipv4, ["10.0.0.3"])
        XCTAssertEqual(wired.ipv6, ["fd00::2"])
        XCTAssertEqual(wired.gateway, "10.0.0.1")
    }

    func testMissingGatewayAndInvalidTargetsDoNotStartARequest() async throws {
        let gateway = NetworkTarget(group: .lan, method: .gateway, address: "192.168.10.1")
        let missing = try await NetworkHealthProbe.measure(gateway, .init())
        XCTAssertEqual(missing, .init(failure: .noGateway))
        for target in [NetworkTarget(group: .internet, method: .ping, address: "192.168.1.1"),
                       NetworkTarget(group: .lan, method: .ping, address: "example.invalid"),
                       NetworkTarget(group: .external, address: "https://example.invalid", enabled: false),
                       NetworkTarget(group: .internet, address: "file:///example")] {
            let result = try await NetworkHealthProbe.measure(target, .init())
            XCTAssertEqual(result, .init(failure: .unavailable))
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NetworkHealthProbe.measure(gateway, .init())
        }
        do { _ = try await cancelled.value; XCTFail("Cancellation must not become a measurement") }
        catch is CancellationError {}
    }

    func testPingUsesOnlyTheSinglePacketRoundTripTime() {
        let success = "1 packets transmitted, 1 packets received\nround-trip min/avg/max/stddev = 1.231/1.231/1.231/0.000 ms\n"
        XCTAssertEqual(NetworkHealthProbe.pingResult(status: 0, output: success), .init(milliseconds: 1.231))
        XCTAssertEqual(NetworkHealthProbe.pingResult(status: 2, output: ""), .init(failure: .timeout))
        XCTAssertEqual(NetworkHealthProbe.pingResult(status: 2, output: "sendto: Operation not permitted"), .init(failure: .permission))
        XCTAssertEqual(NetworkHealthProbe.pingResult(status: 2, output: "sendto: No route to host"), .init(failure: .connection))
        XCTAssertEqual(NetworkHealthProbe.pingResult(status: 0, output: "unexpected output"), .init(failure: .unavailable))
    }

    func testPingDeadlineAndLaunchErrorsHaveSeparateOutcomes() {
        XCTAssertEqual(NetworkHealthProbe.pingFailure(for: RemoteFileError.timeout), .timeout)
        XCTAssertEqual(NetworkHealthProbe.pingFailure(for: CocoaError(.fileReadNoPermission)), .permission)
        XCTAssertEqual(NetworkHealthProbe.pingFailure(for: POSIXError(.EPERM)), .permission)
        XCTAssertEqual(NetworkHealthProbe.pingFailure(for: POSIXError(.EACCES)), .permission)
        XCTAssertEqual(NetworkHealthProbe.pingFailure(for: CocoaError(.fileNoSuchFile)), .unavailable)
    }

    func testHTTPSRequestOnlyRequestsHeadersAndRefusesToFollowRedirects() throws {
        let config = NetworkHealthProbe.configuration(timeout: 7)
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertFalse(config.waitsForConnectivity)
        XCTAssertEqual(config.timeoutIntervalForResource, 7)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/path"))
        let request = NetworkHealthProbe.request(url, timeout: 7)
        XCTAssertEqual(request.httpMethod, "HEAD")
        XCTAssertEqual(request.timeoutInterval, 7)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
        let task = session.dataTask(with: request) // Deliberately never resumed.
        var called = false
        NetworkHealthRequestPolicy().urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) {
            called = true
            XCTAssertNil($0)
        }
        XCTAssertTrue(called)
    }

    func testHTTPSClassifiesServiceResponsesAndRespectsRetryAfter() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid"))
        func sample(_ status: Int, delay: String? = nil) throws -> NetworkMeasurement {
            let headers = delay.map { ["Retry-After": $0] }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            return NetworkHealthProbe.responseResult(response, milliseconds: 43, now: Date(timeIntervalSince1970: 0))
        }
        XCTAssertEqual(try sample(204), .init(milliseconds: 43))
        XCTAssertEqual(try sample(302), .init(milliseconds: 43, failure: .redirect))
        XCTAssertEqual(try sample(403), .init(milliseconds: 43, failure: .http(403)))
        XCTAssertEqual(try sample(429), .init(milliseconds: 43, failure: .http(429), retryAfter: 60))
        XCTAssertEqual(try sample(429, delay: "240").retryAfter, 240)
        XCTAssertEqual(try sample(503, delay: "Thu, 01 Jan 1970 00:02:00 GMT").retryAfter, 120)
    }

    func testMeasurementAcceptsNoContentAndHonorsServiceLimitsWithoutReadingABody() async throws {
        let config = NetworkHealthProbe.configuration(timeout: 5)
        config.protocolClasses = [HealthResponseFixture.self]
        for status in [204, 429] {
            let url = try XCTUnwrap(URL(string: "fixture://health.invalid/\(status)"))
            let request = NetworkHealthProbe.request(url, timeout: 5)
            let result = try await NetworkHealthProbe.readHeaders(request, configuration: config)
            XCTAssertNotNil(result.milliseconds)
            XCTAssertEqual(result.failure, status == 204 ? nil : .http(429))
            XCTAssertEqual(result.retryAfter, status == 204 ? nil : 60)
        }
    }

    func testTransportFailuresAreDistinctFromHTTPResponses() {
        for (code, expected) in [(URLError.Code.cannotFindHost, NetworkFailure.dns), (.dnsLookupFailed, .dns),
                                  (.serverCertificateUntrusted, .tls), (.timedOut, .timeout), (.cannotConnectToHost, .connection),
                                  (.notConnectedToInternet, .unavailable), (.dataNotAllowed, .permission)] {
            XCTAssertEqual(NetworkHealthProbe.failure(for: URLError(code)), expected)
        }
        let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let wrapper = URLError(.notConnectedToInternet, userInfo: [NSUnderlyingErrorKey: denied])
        XCTAssertEqual(NetworkHealthProbe.failure(for: wrapper), .permission)
    }
}

private nonisolated final class HealthResponseFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "fixture" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard request.httpMethod == "HEAD", let url = request.url, let status = Int(url.lastPathComponent),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
