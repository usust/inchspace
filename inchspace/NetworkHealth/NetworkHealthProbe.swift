import Darwin
import Foundation
import Network

nonisolated enum NetworkHealthProbe {
    /// Only the explicitly selected LAN address can receive an echo request. No DNS or shell expansion.
    static func validLocalAddress(_ value: String) -> Bool {
        guard value.utf8.count <= 45, !value.utf8.contains(0), !value.contains("%") else { return false }
        if value.contains(":") {
            guard let address = IPv6Address(value) else { return false }
            return address.isUniqueLocal || address.isLinkLocal
        }
        var raw = in_addr()
        guard inet_pton(AF_INET, value, &raw) == 1 else { return false }
        let ip = UInt32(bigEndian: raw.s_addr)
        guard ip & 255 != 255 else { return false }
        switch (ip >> 24, (ip >> 16) & 255) {
        case (10, _), (172, 16...31), (192, 168), (169, 254): return true
        default: return false
        }
    }

    @concurrent static func measure(_ target: NetworkTarget, _ path: NetworkHealthPath) async throws -> NetworkMeasurement {
        try Task.checkCancellation()
        guard target.enabled, (1...30).contains(target.timeout) else { return .init(failure: .unavailable) }
        switch target.method {
        case .https:
            guard let url = NetworkTarget.httpsURL(target.address) else { return .init(failure: .unavailable) }
            let timeout = TimeInterval(target.timeout)
            return try await readHeaders(request(url, timeout: timeout), configuration: configuration(timeout: timeout))
        case .ping, .gateway:
            guard target.group == .lan else { return .init(failure: .unavailable) }
            let ip = target.method == .gateway ? path.gateway : target.address
            guard let ip, validLocalAddress(ip) else {
                return .init(failure: target.method == .gateway ? .noGateway : .unavailable)
            }
            var address = ip
            if IPv6Address(ip)?.isLinkLocal == true {
                // A link-local IPv6 literal is ambiguous without a single known interface.
                guard !path.device.isEmpty, !path.device.utf8.contains(0), if_nametoindex(path.device) != 0 else {
                    return .init(failure: .unavailable)
                }
                address += "%" + path.device
            }
            return try await ping(address, timeout: target.timeout)
        }
    }

    private static func ping(_ address: String, timeout: Int) async throws -> NetworkMeasurement {
        let ipv6 = address.contains(":")
        // Give IPv4 ping a moment to flush any diagnostic before enforcing the outer deadline.
        // ping6 uses -t for an unrelated query and must rely on the process deadline alone.
        let options = ["-n", "-q", "-c", "1"] + (ipv6 ? [] : ["-t", String(timeout)])
        let deadline = Duration.seconds(timeout) + .milliseconds(ipv6 ? 0 : 250)
        do {
            // The existing process runner bounds output, enforces a monotonic deadline and stops on cancellation.
            let result = try await OpenSSHProcess.run(
                executable: ipv6 ? "/sbin/ping6" : "/sbin/ping", arguments: options + [address],
                environment: ["LC_ALL": "C"], timeout: deadline, outputLimit: 4096
            )
            try Task.checkCancellation()
            return pingResult(status: result.status, output: result.output)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw CancellationError() }
            return .init(failure: pingFailure(for: error))
        }
    }

    static func pingFailure(for error: Error) -> NetworkFailure {
        if case RemoteFileError.timeout = error { return .timeout }
        return denied(error) ? .permission : .unavailable
    }

    static func pingResult(status: Int32, output: String) -> NetworkMeasurement {
        if output.contains("Operation not permitted") || output.contains("Permission denied") {
            return .init(failure: .permission)
        }
        if output.contains("No route to host") || output.contains("Network is unreachable") || output.contains("Host is down") {
            return .init(failure: .connection)
        }
        if status == 2 { return .init(failure: .timeout) }
        // Use the measured ICMP RTT from ping's one-packet summary, excluding process startup time.
        guard status == 0, let line = output.split(whereSeparator: \.isNewline).last,
              line.contains("min/avg/max"), let stats = line.split(separator: "=").last,
              let first = stats.split(separator: "/").first, let rtt = Double(first.trimmingCharacters(in: .whitespaces)),
              rtt.isFinite, rtt >= 0 else { return .init(failure: .unavailable) }
        return .init(milliseconds: rtt)
    }

    static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return config
    }

    static func request(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        request.httpShouldHandleCookies = false
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    static func readHeaders(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> NetworkMeasurement {
        let policy = NetworkHealthRequestPolicy()
        let session = URLSession(configuration: configuration, delegate: policy, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let start = ContinuousClock.now
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: policy)
            let elapsed = start.duration(to: .now).components
            bytes.task.cancel()
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { return .init(failure: .connection) }
            return responseResult(http, milliseconds: Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            return .init(failure: failure(for: error))
        }
    }

    static func responseResult(_ http: HTTPURLResponse, milliseconds: Double, now: Date = .now) -> NetworkMeasurement {
        let code = http.statusCode
        if (200...299).contains(code) { return .init(milliseconds: milliseconds) }
        if (300...399).contains(code) { return .init(milliseconds: milliseconds, failure: .redirect) }
        let delay = retryDelay(http.value(forHTTPHeaderField: "Retry-After"), now: now)
        return .init(milliseconds: milliseconds, failure: .http(code), retryAfter: delay ?? (code == 429 ? 60 : nil))
    }

    private static func retryDelay(_ field: String?, now: Date) -> TimeInterval? {
        guard let value = field?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = UInt(value) { return min(TimeInterval(seconds), Date.distantFuture.timeIntervalSince(now)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    private static func denied(_ error: Error) -> Bool {
        if (error as? CocoaError)?.code == .fileReadNoPermission { return true }
        let nsError = error as NSError
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        for detail in [nsError, underlying].compactMap({ $0 }) where detail.domain == NSPOSIXErrorDomain {
            if detail.code == Int(EPERM) || detail.code == Int(EACCES) { return true }
        }
        return false
    }

    static func failure(for error: Error) -> NetworkFailure {
        if denied(error) { return .permission }
        guard let error = error as? URLError else { return .connection }
        switch error.code {
        case .timedOut: return .timeout
        case .cannotFindHost, .dnsLookupFailed: return .dns
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .serverCertificateHasBadDate, .clientCertificateRejected,
             .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection: return .tls
        case .noPermissionsToReadFile, .dataNotAllowed: return .permission
        case .httpTooManyRedirects, .redirectToNonExistentLocation: return .redirect
        case .notConnectedToInternet, .badURL, .unsupportedURL: return .unavailable
        default: return .connection
        }
    }
}

/// Never follow a redirect or supply authentication material. Leave server trust evaluation to macOS.
nonisolated final class NetworkHealthRequestPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(serverTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }
}
