import Foundation

nonisolated enum TerminalAISecretRedactor {
    // Capture the field and delimiter separately from the value. A quoted value
    // may contain spaces and escaped quotes, or end at a truncated output line.
    private static let assignment = #"(\b(?:[A-Z][A-Z0-9_]*KEY|\w+Key|(?i:[a-z][a-z0-9_]*?(?:key(?=\h*=)|_key|apikey|token|secret|password)|password|passwd|token|secret|(?:api[_-]?)?key))\b["']?\s*[:=]\s*)"#
    private static let rules: [(NSRegularExpression?, String)] = [
        (#"(?s)(-----BEGIN (?:RSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY-----).*?(-----END (?:RSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY-----|\z)"#, "$1\n****\n$2"),
        (#"(?i)(\bBearer\s+)[^\s"',;]+"#, "$1****"),
        (#"(?i)(\b[a-z][a-z0-9+.-]*://[^\s/:@]+:)[^\s/@]+@"#, "$1****@"),
        (#"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#, "****"),
        (assignment + #"(?:(["'])(?:\\.|(?!\2)[^\\\r\n])*(\2|\\?(?=\r|\n|\z))|\S+)"#, "$1$2****$3"),
    ].map { (try? NSRegularExpression(pattern: $0.0), $0.1) }

    static func redact(_ input: String) -> String {
        rules.reduce(input) { value, rule in
            rule.0?.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: rule.1) ?? "****"
        }
    }
}

nonisolated enum TerminalAICommandPolicy {
    private static let safeNames: Set<String> = [
        "pwd", "ls", "whoami", "uname", "which", "whereis", "cat", "head", "tail", "grep", "ps", "printenv",
    ]

    static func isSafe(_ command: String) -> Bool {
        guard let tokens = simpleWords(command), let executable = tokens.first else { return false }
        if safeNames.contains(executable) { return true }
        let arguments = tokens.dropFirst()
        switch executable {
        case "env": return arguments.isEmpty
        case "find":
            // Recognize a small read-only subset. Other predicates and actions require approval.
            let predicates: Set<String> = ["-name", "-iname", "-path", "-type", "-maxdepth", "-mindepth", "-print", "-print0"]
            return arguments.allSatisfy { !$0.hasPrefix("-") || predicates.contains($0) }
        case "git":
            guard let subcommand = arguments.first else { return false }
            let flags = arguments.dropFirst()
            switch subcommand {
            case "branch": return flags.allSatisfy { ["-a", "-r", "-v", "-vv", "--all", "--list", "--remotes", "--show-current"].contains($0) }
            case "remote": return flags.isEmpty || flags.elementsEqual(["-v"]) || flags.elementsEqual(["--verbose"])
            case "status", "diff", "log", "show":
                let display: Set<String> = ["-s", "-b", "--short", "--branch", "--porcelain", "--stat", "--cached", "--staged",
                                            "--name-only", "--name-status", "--oneline", "--graph", "--all", "--decorate", "-n", "--"]
                return flags.allSatisfy { !$0.hasPrefix("-") || display.contains($0) || $0.range(of: #"^-\d+$"#, options: .regularExpression) != nil }
            default: return false
            }
        default: return false
        }
    }

    static func isHighRisk(_ command: String) -> Bool {
        let lowered = command.lowercased()
        let patterns = [
            #"\b(rm|mkfs|shutdown|reboot|pkill|eval|mv|truncate)\b"#,
            #"\bdd\s+.*\bof="#, #"\bdiskutil\s+erase"#, #"\b(chmod|chown)\s+-r\b"#,
            #"\bkill\s+-9\b"#, #"\bgit\s+(reset\s+--hard|clean\s+-[^\s]*f)\b"#,
            #"\bfind\b[^\n]*\s-delete\b"#, #"\bgit\s+push\b[^\n]*\s(?:--force(?:-with-lease)?|-f)\b"#, #">\s*/dev/"#,
            #"\b(drop\s+(database|table)|delete\s+from)\b"#, #"\b(curl|wget)\b[^\n|]*\|\s*(sh|bash|zsh)\b"#,
        ]
        return patterns.contains { lowered.range(of: $0, options: .regularExpression) != nil }
    }

    /// Only automatically approve plain arguments and literal quoted text. The
    /// terminal also handles control bytes and expansions inside double quotes.
    private static func simpleWords(_ command: String) -> [String]? {
        var words: [String] = []
        var word = ""
        var quote: Unicode.Scalar?
        var started = false
        for scalar in command.unicodeScalars {
            guard !CharacterSet.controlCharacters.contains(scalar) else { return nil }
            if scalar == " ", quote == nil {
                if started { words.append(word); word = ""; started = false }
                continue
            }
            started = true
            if let delimiter = quote {
                if scalar == delimiter { quote = nil; continue }
                if delimiter == "\"", "$`!\\".unicodeScalars.contains(scalar) { return nil }
            } else if scalar == "'" || scalar == "\"" {
                quote = scalar
                continue
            } else if "$`!\\;&|<>(){}#*?[]~".unicodeScalars.contains(scalar) {
                return nil
            }
            word.unicodeScalars.append(scalar)
        }
        guard quote == nil else { return nil }
        if started { words.append(word) }
        return words
    }
}
