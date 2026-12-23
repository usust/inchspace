import Darwin
import Foundation

/// Compare decoded query parameters without opening a URL or retaining its origin.
nonisolated enum ToolboxURLParameterAudit {
    static let inputByteLimit = 32 * 1024
    static let itemLimit = 200

    enum Side: String, Sendable { case a = "A", b = "B" }
    enum Query: Sendable { case absent, explicitEmpty, items }
    enum Status: Sendable { case single, same, different, onlyA, onlyB }

    struct Summary: Sendable, Equatable {
        let query: Query
        let hasFragment: Bool
        let count: Int
    }

    struct Entry: Sendable {
        let position: Int
        /// A missing '=' gives nil. An explicit '=' with nothing after it gives "".
        let value: String?

        fileprivate func matches(_ other: Entry) -> Bool {
            switch (value, other.value) {
            case (nil, nil): true
            case let (left?, right?): left.utf8.elementsEqual(right.utf8)
            default: false
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let id: Int
        let key: String
        let occurrence: Int
        let a: Entry?
        let b: Entry?
        let status: Status
        var moved: Bool {
            guard let a, let b else { return false }
            return a.position != b.position
        }
    }

    struct Report: Sendable {
        let id = UUID()
        let form: Bool
        let a: Summary
        let b: Summary?
        let rows: [Row]
    }

    enum Failure: LocalizedError, Equatable, Sendable {
        case tooLarge(Side), multipleLines(Side), invalidURL(Side), credentials(Side), invalidPort(Side), tooManyItems(Side)
        case emptyItem(Side, Int), invalidEscape(Side, Int), invalidUTF8(Side, Int), invalidItem(Side, Int)

        var errorDescription: String? {
            switch self {
            case .tooLarge(let side): "\(side.rawValue) 侧网址超过 32 KiB，请缩短后重试。"
            case .multipleLines(let side): "\(side.rawValue) 侧含换行，请每栏只输入一条单行网址。"
            case .invalidURL(let side): "\(side.rawValue) 侧请输入含主机名的完整 HTTP 或 HTTPS 网址，请检查空白、控制字符与百分号转义。"
            case .credentials(let side): "\(side.rawValue) 侧网址含身份信息，请移除用户名和密码。"
            case .invalidPort(let side): "\(side.rawValue) 侧端口无效，请使用 1 至 65535 的整数端口或省略端口。"
            case .tooManyItems(let side): "\(side.rawValue) 侧第 \(itemLimit + 1) 项超出限制，每侧最多 \(itemLimit) 项。"
            case .emptyItem(let side, let index): "\(side.rawValue) 侧第 \(index) 项为空，请检查多余的 &。"
            case .invalidEscape(let side, let index): "\(side.rawValue) 侧第 \(index) 项含有无效的百分号转义，请使用 % 后跟两位十六进制数。"
            case .invalidUTF8(let side, let index): "\(side.rawValue) 侧第 \(index) 项无法按 UTF-8 解码，请检查字符编码。"
            case .invalidItem(let side, let index): "\(side.rawValue) 侧第 \(index) 项含空白、控制字符或非法字符，请先使用百分号编码。"
            }
        }
    }

    // Swift strings compare canonically equivalent spellings as equal. A byte key
    // keeps those spellings distinct and the occurrence pairs repeated names.
    private struct Identity: Hashable {
        let key: [UInt8]
        let occurrence: Int
    }

    private struct Parsed {
        let summary: Summary
        let keys: [Identity]
        let entries: [Identity: Entry]
    }

    @concurrent static func compare(_ a: String, _ b: String? = nil, form: Bool = false) async throws -> Report {
        try Task.checkCancellation()
        let left = try parse(a, side: .a, form: form)
        let right = try b.map { try parse($0, side: .b, form: form) }
        var keys = left.keys
        if let right { keys.append(contentsOf: right.keys.filter { left.entries[$0] == nil }) }
        var rows = [Row]()
        for key in keys {
            try Task.checkCancellation()
            let a = left.entries[key], b = right?.entries[key]
            let status: Status
            if right == nil { status = .single }
            else if let a, let b { status = a.matches(b) ? .same : .different }
            else { status = a == nil ? .onlyB : .onlyA }
            rows.append(Row(id: rows.count + 1, key: String(decoding: key.key, as: UTF8.self),
                            occurrence: key.occurrence, a: a, b: b, status: status))
        }
        try Task.checkCancellation()
        return Report(form: form, a: left.summary, b: right?.summary, rows: rows)
    }

    private static func parse(_ text: String, side: Side, form: Bool) throws -> Parsed {
        try Task.checkCancellation()
        guard text.utf8.count <= inputByteLimit else { throw Failure.tooLarge(side) }
        let bytes = Array(text.utf8)
        // Split the original bytes first. Foundation may repair malformed escapes,
        // and a '?' inside the fragment is never the start of a query.
        let body = bytes.prefix { $0 != 35 }
        let head = body.prefix { $0 != 63 }
        let hasFragment = body.count < bytes.count
        try validateHead(head, side: side)
        let query = body.dropFirst(head.count + 1)
        let state: Query = head.count == body.count ? .absent : query.isEmpty ? .explicitEmpty : .items
        var keys = [Identity](), entries = [Identity: Entry](), occurrences = [[UInt8]: Int]()
        if !query.isEmpty {
            for item in query.split(separator: 38, maxSplits: itemLimit, omittingEmptySubsequences: false) {
                try Task.checkCancellation()
                let index = keys.count + 1
                guard index <= itemLimit else { throw Failure.tooManyItems(side) }
                guard !item.isEmpty else { throw Failure.emptyItem(side, index) }
                let name = item.prefix { $0 != 61 }
                let key = try decode(name, side: side, item: index, form: form)
                let value = name.count == item.count ? nil : try decode(item.dropFirst(name.count + 1), side: side, item: index, form: form)
                let keyBytes = Array(key.utf8)
                occurrences[keyBytes, default: 0] += 1
                let identity = Identity(key: keyBytes, occurrence: occurrences[keyBytes, default: 0])
                keys.append(identity)
                entries[identity] = Entry(position: index, value: value)
            }
        }
        // A second pasted URL must not disappear into the first URL's fragment.
        // The head and query reject line breaks already, with item-specific errors.
        if hasFragment, String(decoding: bytes[body.endIndex...], as: UTF8.self).contains(where: \.isNewline) {
            throw Failure.multipleLines(side)
        }
        return Parsed(summary: Summary(query: state, hasFragment: hasFragment, count: keys.count), keys: keys, entries: entries)
    }

    private static func validateHead(_ head: ArraySlice<UInt8>, side: Side) throws {
        let invalid = Failure.invalidURL(side)
        let scheme = head.prefix { $0 != 58 }
        guard ["http", "https"].contains(String(decoding: scheme, as: UTF8.self).lowercased()),
              head.dropFirst(scheme.count).starts(with: [58, 47, 47]), !hasForbiddenScalar(head) else { throw invalid }
        let rest = head.dropFirst(scheme.count + 3)
        let authority = rest.prefix { $0 != 47 }
        guard !authority.contains(64) else { throw Failure.credentials(side) }
        if let colon = authority.lastIndex(of: 58), !authority[colon...].contains(93) {
            let digits = authority[(colon + 1)...]
            guard digits.allSatisfy({ (48...57).contains($0) }),
                  let port = UInt16(String(decoding: digits, as: UTF8.self)), port > 0 else { throw Failure.invalidPort(side) }
        }
        // Use the ASCII representation for internationalized domains. Never
        // resolve the host or construct a link from this input.
        guard !authority.contains(37),
              let parts = URLComponents(string: "https://" + String(decoding: authority, as: UTF8.self)),
              parts.user == nil, parts.password == nil, let host = parts.encodedHost, !host.isEmpty else { throw invalid }
        if host.hasPrefix("["), host.hasSuffix("]") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &address) == 1 else { throw invalid }
        } else {
            let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !domain.isEmpty, domain.utf8.count <= 253,
                  domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
                  }) else { throw invalid }
        }
        _ = try decode(rest.dropFirst(authority.count), side: side, item: nil, form: false)
    }

    private static func hasForbiddenScalar(_ raw: ArraySlice<UInt8>) -> Bool {
        String(decoding: raw, as: UTF8.self).unicodeScalars.contains {
            $0.properties.isWhitespace || $0.properties.generalCategory == .control || $0.properties.isBidiControl
        }
    }

    /// Split before decoding, so encoded '&', '=' and '+' stay literal. Validate
    /// the byte stream once, retaining an initial U+FEFF and rejecting invalid UTF-8.
    private static func decode(_ raw: ArraySlice<UInt8>, side: Side, item: Int?, form: Bool) throws -> String {
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: byte - 48
            case 65...70: byte - 55
            case 97...102: byte - 87
            default: nil
            }
        }
        let invalid = item.map { Failure.invalidItem(side, $0) } ?? .invalidURL(side)
        guard !hasForbiddenScalar(raw) else { throw invalid }
        var output = [UInt8]()
        output.reserveCapacity(raw.count)
        var index = raw.startIndex
        while index < raw.endIndex {
            let byte = raw[index]
            switch byte {
            case 37:
                guard index + 2 < raw.endIndex, let high = hex(raw[index + 1]), let low = hex(raw[index + 2]) else {
                    throw item.map { Failure.invalidEscape(side, $0) } ?? .invalidURL(side)
                }
                output.append(high * 16 + low)
                index += 2
            case 43 where form: output.append(32)
            case 34, 60, 62, 92, 94, 96, 123...125: throw invalid
            case 91, 93: // Bracketed names are common in form queries.
                guard item != nil else { throw invalid }
                output.append(byte)
            default: output.append(byte)
            }
            index += 1
        }
        guard let value = String(validating: output, as: UTF8.self) else {
            throw item.map { Failure.invalidUTF8(side, $0) } ?? .invalidURL(side)
        }
        return value
    }

    static func display(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            let properties = scalar.properties
            if scalar == "\\" { result += "\\\\" }
            else if properties.isWhitespace || properties.isBidiControl || properties.isDefaultIgnorableCodePoint ||
                        [.control, .format, .nonspacingMark, .enclosingMark, .privateUse, .unassigned].contains(properties.generalCategory) {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else { result.unicodeScalars.append(scalar) }
        }
        return result
    }
}
