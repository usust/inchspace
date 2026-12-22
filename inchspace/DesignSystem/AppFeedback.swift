import SwiftUI

struct AppStatusBadge: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String
    let severity: AppSeverity
    let symbol: String?
    @Environment(\.backgroundProminence) private var prominence
    init(_ text: String, severity: AppSeverity, symbol: String? = nil) { self.text = text; self.severity = severity; self.symbol = symbol }

    var body: some View {
        Label { Text(text).contentTransition(.numericText()) } icon: {
            Image(systemName: symbol ?? severity.symbol).foregroundStyle(prominence == .increased ? Color.primary : severity.color).contentTransition(.symbolEffect(.replace))
        }.animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: text)
            .font(.callout.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 3)
            .background((prominence == .increased ? Color.primary : severity.color).opacity(0.12), in: Capsule())
            .accessibilityElement(children: .combine)
    }
}

struct AppBanner: View {
    let text: String
    let severity: AppSeverity
    let actionTitle: String
    let retry: (() -> Void)?
    @State private var hidden = false

    init(_ text: String, severity: AppSeverity, actionTitle: String = "重试", retry: (() -> Void)? = nil) {
        self.text = text
        self.severity = severity
        self.actionTitle = actionTitle
        self.retry = retry
    }

    var body: some View {
        Group {
            if !hidden {
                HStack(alignment: .firstTextBaseline, spacing: AppTokens.inlineGap) {
                    Image(systemName: severity.symbol).foregroundStyle(severity.color).accessibilityHidden(true)
                    Text(text).font(.callout).textSelection(.enabled)
                    Spacer(minLength: 4)
                    if let retry { Button(actionTitle, action: retry).buttonStyle(.bordered) }
                }.padding(AppTokens.rowGap).appSurface()
            }
        }
        .task(id: text) {
            hidden = false
            AccessibilityNotification.Announcement(text).post()
            if severity == .success {
                do { try await Task.sleep(for: .seconds(3)); hidden = true } catch { }
            }
        }
    }
}

struct AppEmptyState: View {
    @Environment(\.workspaceDestination) private var destination
    let title: String
    let symbol: String
    let description: String
    let actionTitle: String?
    let action: (() -> Void)?

    init(_ title: String, symbol: String, description: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.description = description
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        ContentUnavailableView {
            if let destination, action != nil, !symbol.contains("magnifyingglass") {
                VStack(spacing: AppTokens.rowGap) {
                    OverviewToolIcon(destination, size: 56)
                    Text(title).font(AppTokens.pageTitle).accessibilityAddTraits(.isHeader)
                }
            } else {
                Label(title, systemImage: symbol)
            }
        } description: { Text(description) } actions: {
            if let actionTitle, let action { Button(actionTitle, action: action).buttonStyle(WorkspacePrimaryButtonStyle()) }
        }
    }
}
