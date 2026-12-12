import Foundation

enum RunnerWebAddress {
    static func httpURL(_ address: String) -> URL? {
        guard let components = URLComponents(string: address),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.rangeOfPort == nil || (1...65535).contains(components.port ?? 0) else { return nil }
        return components.url
    }

    static func detectedURL(in line: String) -> URL? {
        guard line.contains("://") else { return nil }
        // Dev servers can color individual parts of the URL, including the port.
        let plain = line.replacing(#/\x1B\[[0-?]*[ -\/]*[@-~]/#, with: "")
        guard let match = plain.firstMatch(of: #/(?i)https?://[^\s<>"']+/#) else { return nil }
        let prefix = plain[..<match.range.lowerBound].trimmingCharacters(in: .whitespaces)
        let suffix = plain[match.range.upperBound...].trimmingCharacters(in: .whitespaces)
        // Match a server announcement or a URL on its own line. Other log lines
        // can mention upstream APIs, failed requests, or documentation.
        let isAnnouncement = prefix.contains(#/(?i)\b(?:local(?: URL)?|loopback)\s*:$|\b(?:running|listening|serving|server|available|ready|started)\s+(?:at|on)\s*:?$/#)
        let isHTTPServerBanner = prefix.hasPrefix("Serving HTTP on ") && prefix.hasSuffix("(")
        guard (prefix.isEmpty && suffix.isEmpty) || isAnnouncement || isHTTPServerBanner else { return nil }

        var address = match.output
        if isHTTPServerBanner, address.hasSuffix(")") { address = address.dropLast() }
        if address.hasSuffix(","), suffix.hasPrefix("http") { address = address.dropLast() }
        guard let url = httpURL(String(address)), var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased() else { return nil }
        switch host {
        case "localhost", "127.0.0.1", "[::1]": return url
        case "0.0.0.0": components.host = "127.0.0.1"
        case "[::]": components.host = "[::1]"
        default: return nil
        }
        return components.url
    }
}
