import Foundation

nonisolated enum FeatureAccessLevel: Int, Codable, CaseIterable, Comparable, Sendable {
    case localOnly = 0
    case summary = 1
    case localSelection = 2
    case confirmedAction = 3
    case configuration = 4

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The highest controlled integration a destination permits. This is a policy ceiling, not a
/// claim that every permitted level has an implemented tool. Raw content can still remain local
/// when the same destination supports state summaries, confirmed actions or configuration.
nonisolated struct FeatureCapability: Equatable, Sendable {
    let state: FeatureAccessLevel
    let action: FeatureAccessLevel?
    let configuration: FeatureAccessLevel?
    let rawContentStaysLocal: Bool

    var highestLevel: FeatureAccessLevel {
        [state, action, configuration].compactMap { $0 }.max() ?? .localOnly
    }
}

/// Single declaration of what the AI gateway may safely integrate for every visible destination.
/// `allows(_:)` is the runtime admission check used before any tool schema is exposed to a model.
nonisolated enum FeatureCapabilityRegistry {
    static func capability(for destination: SidebarDestination) -> FeatureCapability {
        switch destination {
        case .overview:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .workspace:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .aiChat:
            .init(state: .localSelection, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .projects:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .terminal:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .runner:
            .init(state: .localSelection, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .toolbox:
            .init(state: .localOnly, action: .localOnly, configuration: nil, rawContentStaysLocal: true)
        case .pythonEnvironments:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .environmentVariables:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .radixCalculator:
            .init(state: .localOnly, action: .localOnly, configuration: nil, rawContentStaysLocal: true)
        case .codexChats:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .servers:
            .init(state: .localSelection, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .macLink:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .remoteFiles:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .fileSync:
            .init(state: .localSelection, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .directoryComparison:
            .init(state: .localSelection, action: nil, configuration: nil, rawContentStaysLocal: true)
        case .pdfPageSizes:
            .init(state: .localSelection, action: nil, configuration: nil, rawContentStaysLocal: true)
        case .fileEncoding:
            .init(state: .localSelection, action: nil, configuration: nil, rawContentStaysLocal: true)
        case .autoArchive:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .archiveCleaner:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .developer:
            .init(state: .summary, action: .confirmedAction, configuration: .confirmedAction, rawContentStaysLocal: true)
        case .portManager:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .hotspot:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .networkHealth:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .appLanguage:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .appRepair:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .sleepConfiguration:
            .init(state: .summary, action: .confirmedAction, configuration: .confirmedAction, rawContentStaysLocal: true)
        case .screenTranslation:
            .init(state: .summary, action: .confirmedAction, configuration: nil, rawContentStaysLocal: true)
        case .qrCodeReader:
            .init(state: .localSelection, action: nil, configuration: nil, rawContentStaysLocal: true)
        case .imageMetadata:
            .init(state: .localSelection, action: nil, configuration: nil, rawContentStaysLocal: true)
        case .workdays:
            .init(state: .localOnly, action: .localOnly, configuration: nil, rawContentStaysLocal: true)
        case .transferEstimate:
            .init(state: .localOnly, action: .localOnly, configuration: nil, rawContentStaysLocal: true)
        case .desktopPet:
            .init(state: .summary, action: .confirmedAction, configuration: .configuration, rawContentStaysLocal: true)
        case .bitwarden:
            .init(state: .localSelection, action: .localSelection, configuration: nil, rawContentStaysLocal: true)
        }
    }

    static let all: [SidebarDestination: FeatureCapability] = Dictionary(
        uniqueKeysWithValues: SidebarDestination.allCases.map { ($0, capability(for: $0)) }
    )

    static func allows(_ tool: AIChatTool) -> Bool {
        let capability = capability(for: tool.destination)
        if tool.isConfiguration {
            return capability.configuration == .configuration
        }
        if tool == .openBitwarden {
            return capability.action == .localSelection
        }
        if tool.isOperation {
            return capability.action == .confirmedAction || capability.action == .configuration
        }
        return capability.state >= .summary
    }
}
