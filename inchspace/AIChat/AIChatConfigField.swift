import Foundation

nonisolated enum AIConfigValue: Hashable, Sendable {
    case bool(Bool), int(Int), number(Double), string(String)

    var label: String {
        switch self {
        case .bool(let value): value ? "开启" : "关闭"
        case .int(let value): String(value)
        case .number(let value): String(value)
        case .string(let value): value.isEmpty ? "空" : value
        }
    }
}

nonisolated enum AIConfigKind: Equatable, Sendable {
    case bool, int(ClosedRange<Int>), number(ClosedRange<Double>), choice([String]), text(Int)

    var hint: String {
        switch self {
        case .bool: "true/false"
        case .int(let range): "整数 \(range.lowerBound)…\(range.upperBound)"
        case .number(let range): "数值 \(range.lowerBound)…\(range.upperBound)"
        case .choice(let choices): choices.joined(separator: "|")
        case .text(let limit): "文字≤\(limit)字"
        }
    }

    func accepts(_ value: AIConfigValue) -> Bool {
        switch (self, value) {
        case (.bool, .bool): true
        case let (.int(range), .int(number)): range.contains(number)
        case let (.number(range), .number(number)): number.isFinite && range.contains(number)
        case let (.choice(options), .string(text)): options.contains(text)
        case let (.text(limit), .string(text)):
            text.count <= limit && text.rangeOfCharacter(from: .controlCharacters) == nil
        default: false
        }
    }
}

/// Names, fingerprints and IDs stay on the Mac, including while a card is waiting.
nonisolated struct AIConfigTarget: Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    var detail = ""
    var version = ""
}

@MainActor
struct AIConfigField {
    let key: String
    let title: String
    let kind: AIConfigKind
    let reset: AIConfigValue?
    let risk: String?
    let privateValue: Bool
    let targets: (() throws -> [AIConfigTarget])?
    let create: ((String) async throws -> UUID)?
    private let check: (AIConfigValue) throws -> Void
    let read: (UUID?) throws -> AIConfigValue
    let write: (AIConfigValue, UUID?) async throws -> Void
    var riskForTarget: ((UUID?) -> String?)?

    func risk(for id: UUID?) -> String? {
        if let riskForTarget { return riskForTarget(id) }
        return risk
    }

    init(_ key: String, _ title: String, _ kind: AIConfigKind, reset: AIConfigValue? = nil,
         risk: String? = nil, privateValue: Bool = false,
         validate: @escaping (AIConfigValue) throws -> Void = { _ in },
         read: @escaping () throws -> AIConfigValue, write: @escaping (AIConfigValue) async throws -> Void) {
        self.key = key
        self.title = title
        self.kind = kind
        self.reset = reset
        self.risk = risk
        self.privateValue = privateValue
        self.check = validate
        self.targets = nil
        self.create = nil
        self.read = { _ in try read() }
        self.write = { value, _ in try await write(value) }
    }

    init(_ key: String, _ title: String, _ kind: AIConfigKind, reset: AIConfigValue? = nil,
         risk: String? = nil, privateValue: Bool = false,
         validate: @escaping (AIConfigValue) throws -> Void = { _ in },
         targets: @escaping () throws -> [AIConfigTarget], create: ((String) async throws -> UUID)? = nil,
         read: @escaping (UUID) throws -> AIConfigValue, write: @escaping (AIConfigValue, UUID) async throws -> Void) {
        self.key = key
        self.title = title
        self.kind = kind
        self.reset = reset
        self.risk = risk
        self.privateValue = privateValue
        self.check = validate
        self.targets = targets
        self.create = create
        self.read = { id in
            guard let id else { throw AIChatToolError.staleTarget }
            return try read(id)
        }
        self.write = { value, id in
            guard let id else { throw AIChatToolError.staleTarget }
            try await write(value, id)
        }
    }

    func validate(_ value: AIConfigValue) throws {
        guard kind.accepts(value) else { throw AIChatToolError.invalidCall }
        try check(value)
    }

    var displayTitle: String {
        String(title.prefix(while: { !"（，".contains($0) }))
    }

    var definition: String {
        "\(key) \(title) \(kind.hint)" + (targets == nil ? "" : " 需target") + (reset == nil ? "" : " 可重置")
    }

    func display(_ value: AIConfigValue) -> String {
        if privateValue { return "仅本机可见" }
        return value.label
    }
}
