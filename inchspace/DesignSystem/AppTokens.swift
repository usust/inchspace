import SwiftUI

enum AppTokens {
    static let surfaceCard = Color(nsColor: .controlBackgroundColor)
    static let surfaceInset = Color.primary.opacity(0.04)
    static let surfaceHover = Color.primary.opacity(0.06)
    static let separator = Color(nsColor: .separatorColor)
    static let pageTitle = Font.title2.weight(.semibold)
    static let sectionTitle = Font.title3.weight(.semibold)
    static let inlineGap: CGFloat = 8
    static let rowGap: CGFloat = 12
    static let cardPadding: CGFloat = 16
    static let compactMargin: CGFloat = 20
    static let pageMargin: CGFloat = 24
    static let sectionGap: CGFloat = 24
    static let minRowHeight: CGFloat = 44
    static let radiusControl: CGFloat = 8
    static let radiusCard: CGFloat = 12
    static let radiusPanel: CGFloat = 16
    static let radiusFloating: CGFloat = 20
    static let sheetCompact: CGFloat = 480
    static let sheetStandard: CGFloat = 560
    static let sheetWide: CGFloat = 640
    static let formWidth: CGFloat = 720
    static let browserWidth: CGFloat = 1120
    static let compactWidth: CGFloat = 720
    static let inspectorBreakpoint: CGFloat = 980
    static let inspectorWidth: CGFloat = 320
    static let sidebarBreakpoint: CGFloat = 1000
}

enum AppSeverity {
    case success, warning, error, info, unknown, neutral, pending, inProgress

    var color: Color {
        switch self {
        case .success: .green
        case .warning, .pending: .orange
        case .error: .red
        case .info, .inProgress: .blue
        case .unknown, .neutral: .secondary
        }
    }

    var symbol: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .info: "info.circle.fill"
        case .unknown: "questionmark.circle"
        case .neutral: "stop.circle"
        case .pending: "clock"
        case .inProgress: "arrow.triangle.2.circlepath"
        }
    }
}
