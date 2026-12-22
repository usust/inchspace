import SwiftUI

enum AppMotion {
    static let feedback = Animation.easeOut(duration: 0.16)
    static let transition = Animation.spring(response: 0.28, dampingFraction: 0.9)
}

struct AppFeatureTitle: View {
    let title: String
    let subtitle: String?
    let subtitleLineLimit: Int?
    let tool: SidebarDestination?

    init(_ title: String, subtitle: String? = nil, subtitleLineLimit: Int? = nil, tool: SidebarDestination? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleLineLimit = subtitleLineLimit
        self.tool = tool
    }

    var body: some View {
        HStack(spacing: AppTokens.rowGap) {
            if let tool { OverviewToolIcon(tool, size: subtitle == nil ? 32 : 40) }
            labels
        }
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(AppTokens.pageTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(subtitleLineLimit)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct WorkspacePrimaryButtonStyle: ButtonStyle {
    var height: CGFloat = 32
    var minWidth: CGFloat = 0
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: height * 0.27, style: .continuous)
        configuration.label
            .labelStyle(.titleAndIcon).lineLimit(1)
            .font(.system(size: height > 32 ? 15 : 14, weight: .semibold))
            .padding(.horizontal, 14).frame(minWidth: minWidth, minHeight: height)
            .foregroundStyle(isEnabled ? .white : Color.secondary)
            .background {
                if isEnabled { shape.fill(Color.accentColor.gradient) }
                else { shape.fill(AppTokens.surfaceHover) }
            }
            .overlay {
                if focused { shape.strokeBorder(.white.opacity(0.8), lineWidth: 2).allowsHitTesting(false) }
            }
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

struct WorkspaceOutlineButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let tint = prominence == .increased ? Color.white : Color.accentColor
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return configuration.label
            .font(.body.weight(.medium)).lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 12).frame(minHeight: 26)
            .background(tint.opacity(configuration.isPressed ? 0.16 : 0), in: shape)
            .overlay { shape.strokeBorder(tint.opacity(contrast == .increased ? 0.95 : 0.5)).allowsHitTesting(false) }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
    }
}

private struct AppSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content.background(AppTokens.surfaceCard, in: shape)
            .overlay {
                shape.strokeBorder(contrast == .increased ? Color.primary.opacity(0.35) : AppTokens.separator, lineWidth: 1 / displayScale)
                    .allowsHitTesting(false)
            }
    }
}

struct AppCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CardBody(configuration: configuration)
    }

    private struct CardBody: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: AppTokens.radiusCard, style: .continuous)
            configuration.label
                .contentShape(shape)
                .overlay {
                    shape.strokeBorder(Color.accentColor.opacity(isEnabled && (isHovered || isFocused) ? 0.8 : 0), lineWidth: isFocused ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
                .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.5)
                .onHover { isHovered = $0 }
                .animation(reduceMotion ? nil : AppMotion.feedback, value: isHovered)
                .animation(reduceMotion ? nil : AppMotion.feedback, value: configuration.isPressed)
        }
    }
}

struct AppIconTile: View {
    let symbol: String
    var size: CGFloat = 32

    var body: some View {
        let side: CGFloat = size <= 24 ? 24 : (size <= 40 ? 32 : 44)
        Image(systemName: symbol)
            .font(side == 24 ? .body : (side == 32 ? .title3 : .title2))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(Color.accentColor)
            .frame(width: side, height: side)
            .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: AppTokens.radiusControl))
            .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    @Entry var compactToolHeader = false
}

private struct WorkspaceHeaderButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: AppTokens.radiusControl)
        configuration.label
            .font(.body.weight(.medium)).padding(.horizontal, 7)
            .frame(minWidth: 32, minHeight: 32)
            .contentShape(shape)
            .background(.primary.opacity(configuration.isPressed ? 0.16 : (enabled && hovered ? 0.1 : 0.055)), in: shape)
            .overlay { if focused { shape.strokeBorder(Color.accentColor, lineWidth: 2) } }
            .opacity(enabled ? 1 : 0.48)
            .onHover { hovered = $0 }
    }
}

private struct WorkspaceToolHeader<Actions: View>: View {
    let destination: SidebarDestination
    let subtitle: String
    @ViewBuilder var actions: () -> Actions
    @Environment(\.compactToolHeader) private var compact

    var body: some View {
        HStack(spacing: AppTokens.rowGap) {
            OverviewToolIcon(destination, size: compact ? 36 : 44)
            VStack(alignment: .leading, spacing: compact ? 1 : 3) {
                Text(destination.title).font(.system(size: compact ? 17 : 20, weight: .bold))
                    .lineLimit(1).accessibilityAddTraits(.isHeader)
                let description = subtitle.isEmpty ? destination.summary : subtitle
                Text(description).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .truncationMode(.middle).help(description)
            }
            Spacer(minLength: 0)
            HStack(spacing: AppTokens.inlineGap, content: actions)
                .menuStyle(.button)
                .labelStyle(.iconOnly).buttonStyle(WorkspaceHeaderButtonStyle())
                .controlSize(.large).menuIndicator(.hidden).lineLimit(1).layoutPriority(1)
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, compact ? 8 : 14)
        .frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
        .background {
            LinearGradient(colors: [.blue.opacity(0.06), .indigo.opacity(0.025), .blue.opacity(0.035)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
    }
}

extension View {
    func appPrimaryToolbarAction() -> some View {
        labelStyle(.titleAndIcon)
            .buttonStyle(WorkspacePrimaryButtonStyle())
    }

    func appWindowToolbar<Actions: View>(_ destination: SidebarDestination, subtitle: String = "",
                                         @ViewBuilder actions: @escaping () -> Actions) -> some View {
        VStack(spacing: 0) {
            WorkspaceToolHeader(destination: destination, subtitle: subtitle, actions: actions)
            self.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(destination.title)
        .navigationSubtitle(subtitle)
    }

    func appFeatureHeaderBackground() -> some View {
        padding(.horizontal, AppTokens.cardPadding)
            .padding(.vertical, AppTokens.rowGap)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
    }

    func appSurface(cornerRadius: CGFloat = AppTokens.radiusCard) -> some View {
        modifier(AppSurfaceModifier(cornerRadius: cornerRadius))
    }
}
