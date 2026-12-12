import Foundation

struct QuickSSHAddress: Equatable {
    let host: String
    let user: String?
    let port: Int

    init?(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: \.isNewline) else { return nil }
        var target: String
        var requestedPort: Int?
        if value.hasPrefix("ssh ") || value.hasPrefix("ssh\t") {
            var words = value.split(whereSeparator: \.isWhitespace).dropFirst()
            var destination: String?
            while let word = words.popFirst() {
                if word == "-p" || word.hasPrefix("-p") {
                    let portText = word == "-p" ? words.popFirst() : word.dropFirst(2)
                    guard requestedPort == nil, let portText, let number = Int(portText), (1...65535).contains(number) else { return nil }
                    requestedPort = number
                } else {
                    guard !word.hasPrefix("-"), destination == nil else { return nil }
                    destination = String(word)
                }
            }
            guard let destination else { return nil }
            target = destination
        } else { target = value }
        if !target.lowercased().hasPrefix("ssh://") { target = "ssh://" + target }
        guard let parts = URLComponents(string: target), parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/", let rawHost = parts.host, !rawHost.isEmpty,
              requestedPort == nil || parts.port == nil else { return nil }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let hostCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-:_"))
        let userCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.-"))
        guard !host.isEmpty, !host.hasPrefix("-"), host.unicodeScalars.allSatisfy(hostCharacters.contains),
              parts.user.map({ !$0.isEmpty && !$0.hasPrefix("-") && $0.unicodeScalars.allSatisfy(userCharacters.contains) }) ?? true,
              (1...65535).contains(requestedPort ?? parts.port ?? 22) else { return nil }
        self.host = host
        user = parts.user
        port = requestedPort ?? parts.port ?? 22
    }
}
