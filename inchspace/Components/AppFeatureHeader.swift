import SwiftUI

enum AppLayout {
    static let pagePadding: CGFloat = 24
    static let sectionSpacing: CGFloat = 22
    static let contentMaxWidth: CGFloat = 1160
    static let cardRadius: CGFloat = 17
    static let featureHeaderHorizontalPadding: CGFloat = 18
    static let featureHeaderVerticalPadding: CGFloat = 12
    static let featureHeaderSpacing: CGFloat = 12
}

enum AppMotion {
    static let feedback = Animation.easeOut(duration: 0.16)
    static let transition = Animation.spring(response: 0.28, dampingFraction: 0.9)
}

enum AppPalette {
    static let canvas = adaptive(light: 0xF5F6F2, dark: 0x191D1C)
    static let card = adaptive(light: 0xFDFEFB, dark: 0x252A28)
    static let ink = adaptive(light: 0x202C28, dark: 0xF1F4EF)
    static let pine = adaptive(light: 0x276852, dark: 0x8BD2AE)
    static let blue = adaptive(light: 0x3C6B8B, dark: 0x8FC1DF)
    static let ochre = adaptive(light: 0x94642C, dark: 0xE7BC80)
    static let violet = adaptive(light: 0x74638F, dark: 0xC6AFDE)
    static let slate = adaptive(light: 0x516A68, dark: 0xADCECA)

    private static func adaptive(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
}

struct AppPageBackground: View {
    var body: some View {
        AppPalette.canvas.ignoresSafeArea().allowsHitTesting(false)
    }
}

struct AppFeatureTitle: View {
    let title: String
    let subtitle: String?
    let subtitleLineLimit: Int?

    init(_ title: String, subtitle: String? = nil, subtitleLineLimit: Int? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleLineLimit = subtitleLineLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(AppPalette.ink)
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

private struct AppGlassSurface: ViewModifier {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency || contrast == .increased {
            content.background(AppPalette.card, in: shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.30)).allowsHitTesting(false) }
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

private struct AppSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content.background(AppPalette.card, in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.35 : 0.10), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(scheme == .dark ? 0.09 : 0.025), radius: 4, y: 2)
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
            let shape = RoundedRectangle(cornerRadius: AppLayout.cardRadius, style: .continuous)
            configuration.label
                .contentShape(shape)
                .overlay {
                    shape.strokeBorder(AppPalette.pine.opacity(isEnabled && (isHovered || isFocused) ? 0.8 : 0), lineWidth: isFocused ? 2 : 1)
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
    var color: Color = AppPalette.pine
    var size: CGFloat = 40

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [color.opacity(0.09), color.opacity(0.20)], startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
            .overlay { shape.strokeBorder(color.opacity(0.17), lineWidth: 0.75) }
            .accessibilityHidden(true)
    }
}

extension View {
    func appGlassSurface(cornerRadius: CGFloat) -> some View {
        modifier(AppGlassSurface(radius: cornerRadius))
    }

    func appFeatureHeaderBackground() -> some View {
        padding(.horizontal, AppLayout.featureHeaderHorizontalPadding)
            .padding(.vertical, AppLayout.featureHeaderVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .appGlassSurface(cornerRadius: 19)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
    }

    func appSurface(cornerRadius: CGFloat = AppLayout.cardRadius) -> some View {
        modifier(AppSurfaceModifier(cornerRadius: cornerRadius))
    }
}
