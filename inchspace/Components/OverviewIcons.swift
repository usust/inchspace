import SwiftUI

/// Artwork uses a 56 pt canvas so the small details scale with the icon.
struct OverviewToolIcon: View {
    private let item: SidebarDestination
    private let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    init(_ item: SidebarDestination, size: CGFloat = 56) {
        self.item = item
        self.size = size
    }

    private var palette: (top: Color, bottom: Color) {
        switch item {
        case .projects: (ink(0x57A7FF), ink(0x3650CC))
        case .toolbox: (ink(0xC28CFF), ink(0x683AC4))
        case .terminal: (ink(0x60646D), ink(0x1F2228))
        case .hotspot, .screenTranslation: (ink(0x9087FF), ink(0x324FFE))
        case .macLink: (ink(0x51B9F4), ink(0x3648B7))
        case .networkHealth: (ink(0x2CCDB3), ink(0x0963AC))
        case .remoteFiles, .appLanguage: (ink(0x31B7FF), ink(0x0068EF))
        case .portManager, .codexChats: (ink(0xA273FF), ink(0x382BCF))
        case .developer, .fileSync: (ink(0x5BDF61), ink(0x009B35))
        case .directoryComparison: (ink(0x38CBCC), ink(0x08778A))
        case .pdfPageSizes: (ink(0xF67962), ink(0xBA293C))
        case .fileEncoding: (ink(0x7EA5F2), ink(0x275598))
        case .qrCodeReader: (ink(0x39BAA5), ink(0x006964))
        case .imageMetadata: (ink(0x719EEB), ink(0x4944AD))
        case .workdays: (ink(0x66D5A4), ink(0x15805A))
        case .transferEstimate: (ink(0x48C6EB), ink(0x1756B6))
        case .archiveCleaner, .pythonEnvironments: (ink(0xFFCC56), ink(0xEE8C00))
        case .runner, .appRepair: (ink(0xFF8582), ink(0xE53358))
        case .servers, .sleepConfiguration: (ink(0x727CAE), ink(0x2D355B))
        case .autoArchive: (ink(0xFFAF60), ink(0xF06429))
        case .desktopPet: (ink(0xFFAD87), ink(0xEB467F))
        case .bitwarden: (ink(0x549AFF), ink(0x175DDC))
        case .radixCalculator: (ink(0x39C8BD), ink(0x096697))
        default: (ink(0x44C7D9), ink(0x00789B))
        }
    }

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: 15, style: .continuous)
        let colors = palette
        tile.fill(.linearGradient(colors: [colors.top, colors.bottom], startPoint: .topLeading, endPoint: .bottom))
            .overlay {
                tile.fill(.linearGradient(colors: [.white.opacity(0.27), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.26)))
                tile.strokeBorder(.white.opacity(scheme == .dark ? 0.28 : 0.18), lineWidth: 1)
                emblem.shadow(color: .black.opacity(0.22), radius: 1.4, y: 1.2)
            }
            .frame(width: 56, height: 56)
            .shadow(color: colors.bottom.opacity(0.24), radius: 3, y: 3)
            .scaleEffect(size / 56)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var emblem: some View {
        switch item {
        case .terminal:
            Path { path in
                path.addLines([CGPoint(x: 13, y: 15), CGPoint(x: 21, y: 22.5), CGPoint(x: 13, y: 30)])
                path.move(to: CGPoint(x: 26, y: 30))
                path.addLine(to: CGPoint(x: 40, y: 30))
            }.stroke(.white, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
        case .remoteFiles:
            OverviewFolder(sync: false)
        case .directoryComparison:
            ZStack {
                Image(systemName: "folder.fill").font(.system(size: 25)).foregroundStyle(ink(0x9CF4E9)).offset(x: -5, y: -6)
                Image(systemName: "folder.fill").font(.system(size: 25)).foregroundStyle(.white).offset(x: 5, y: 5)
                Image(systemName: "equal").font(.system(size: 12, weight: .heavy)).foregroundStyle(ink(0x08778A)).offset(x: 5, y: 7)
            }
        case .radixCalculator:
            VStack(spacing: 4) {
                Text("1010").font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(ink(0x065565)).frame(width: 36, height: 14)
                    .background(gloss(0xFFFFFF, 0xC2F5F2), in: .rect(cornerRadius: 3))
                ForEach(0..<2) { _ in
                    HStack(spacing: 3) {
                        ForEach(0..<4) { column in
                            RoundedRectangle(cornerRadius: 2).fill(column == 3 ? ink(0xFFD47D) : .white)
                                .frame(width: 7, height: 6)
                        }
                    }
                }
            }
        case .portManager:
            VStack(spacing: 3) {
                ForEach(0..<2) { _ in
                    HStack {
                        Capsule().fill(.white).frame(width: 8, height: 2)
                        Spacer()
                        Circle().fill(ink(0x80F99F)).frame(width: 4, height: 4)
                    }
                    .padding(.horizontal, 5).frame(width: 39, height: 15)
                    .background(gloss(0xC2B4FF, 0x8971F2), in: .rect(cornerRadius: 3))
                    .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.white.opacity(0.55), lineWidth: 0.6) }
                }
            }
        case .developer:
            ZStack {
                ForEach(0..<3) { i in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(gloss(0xFFFFFF, 0xB2F1BC))
                        .frame(width: 28, height: 28)
                        .rotationEffect(.degrees(45)).scaleEffect(x: 1, y: 0.54)
                        .opacity(0.64 + Double(i) * 0.16)
                        .shadow(color: ink(0x006D14).opacity(0.55), radius: 1, y: 1.5)
                        .offset(y: CGFloat(1 - i) * 7)
                }
            }
        case .archiveCleaner:
            VStack(spacing: 0) {
                ForEach(0..<14) { i in
                    Rectangle().fill(.white).frame(width: 5, height: 1.5)
                        .offset(x: i.isMultiple(of: 2) ? 1.5 : -1.5)
                }
                RoundedRectangle(cornerRadius: 2).stroke(gloss(0xFFFFFF, 0xDEE1E9), lineWidth: 3)
                    .frame(width: 8, height: 12)
                    .overlay(alignment: .top) { Capsule().fill(.white).frame(width: 5, height: 8).offset(y: -4) }
            }.offset(y: -11.5)
        default:
            let hotspot = item == .hotspot
            Image(systemName: hotspot ? "dot.radiowaves.left.and.right" : item.systemImage)
                .resizable().scaledToFit().fontWeight(.medium)
                .foregroundStyle(gloss(0xFFFFFF, 0xDAEEFF))
                .frame(width: hotspot ? 39 : 34, height: 31)
        }
    }
}

struct OverviewServerIcon: View {
    let isMac: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Capsule().fill(ink(0x2B3343)).frame(width: 40, height: 3)
                .offset(x: 7, y: isMac ? 31 : 35)
            if isMac {
                frontPanel.offset(x: 1, y: 16)
            } else {
                frontPanel.offset(x: 1, y: 9)
                frontPanel.offset(x: 1, y: 23)
            }
            lid.fill(isMac ? gloss(0xBDC2D1, 0xF8F9FE) : gloss(0x46516C, 0x939FC1))
                .overlay { lid.stroke(.white.opacity(0.42), lineWidth: 0.6) }
        }
        .frame(width: 54, height: 42, alignment: .topLeading)
        .compositingGroup()
        .shadow(color: .black.opacity(0.23), radius: 1.4, y: 2)
        .accessibilityHidden(true)
    }

    private var lid: Path {
        let back: CGFloat = isMac ? 7 : 3
        let front: CGFloat = isMac ? 19 : 12
        return Path { path in
            path.move(to: CGPoint(x: 10, y: back))
            path.addLine(to: CGPoint(x: 44, y: back))
            path.addQuadCurve(to: CGPoint(x: 49, y: back + 2), control: CGPoint(x: 48, y: back))
            path.addLine(to: CGPoint(x: 52.5, y: front - 3))
            path.addQuadCurve(to: CGPoint(x: 49, y: front), control: CGPoint(x: 54, y: front))
            path.addLine(to: CGPoint(x: 5, y: front))
            path.addQuadCurve(to: CGPoint(x: 1.5, y: front - 3), control: CGPoint(x: 0, y: front))
            path.addLine(to: CGPoint(x: 5, y: back + 2))
            path.addQuadCurve(to: CGPoint(x: 10, y: back), control: CGPoint(x: 6, y: back))
            path.closeSubpath()
        }
    }

    private var frontPanel: some View {
        let metal = isMac
            ? [0x777C89, 0xEAEBF1, 0xC9CCD5, 0xBFC3CF, 0xB5B8C2, 0x777B89, 0xD6D8DE]
            : [0x232E4B, 0x505C7D, 0x414C6D, 0x37415D, 0x303C5E, 0x202945, 0x4D5874]
        return RoundedRectangle(cornerRadius: 3)
            .fill(.linearGradient(colors: metal.map(ink), startPoint: .leading, endPoint: .trailing))
            .frame(width: 52, height: isMac ? 17 : 13)
            .overlay {
                HStack(spacing: 2) {
                    if isMac {
                        Capsule().fill(ink(0x333A47)).frame(width: 5, height: 1.5)
                        Capsule().fill(ink(0x333A47)).frame(width: 5, height: 1.5)
                        Spacer()
                        Circle().fill(.white).frame(width: 1.5, height: 1.5)
                        Circle().fill(ink(0x2B3241)).frame(width: 2.5, height: 2.5)
                    } else {
                        Circle().fill(ink(0x1A2232)).frame(width: 3, height: 3)
                        Spacer()
                        ForEach(0..<4) { _ in
                            Circle().fill(ink(0x70D7FF)).frame(width: 2, height: 2)
                        }
                    }
                }.padding(.horizontal, 8).offset(y: 1)
            }
    }
}

struct OverviewSyncIcon: View {
    var body: some View {
        OverviewFolder(sync: true)
            .scaleEffect(1.14).rotationEffect(.degrees(-3))
            .shadow(color: ink(0x017B66).opacity(0.28), radius: 1.2, y: 2)
            .frame(width: 54, height: 42)
            .accessibilityHidden(true)
    }
}

private struct OverviewFolder: View {
    let sync: Bool

    var body: some View {
        Image(systemName: "folder.fill").resizable()
            .foregroundStyle(sync ? gloss(0x9DF2CD, 0x39B696) : gloss(0xCAF4FF, 0x169EFF))
            .frame(width: 38, height: 32)
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(sync ? gloss(0xCAFFEE, 0x89DEC4) : gloss(0xBDE8FF, 0x67BFFE))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.6), lineWidth: 0.7) }
                    .frame(height: 24)
                    .shadow(color: .black.opacity(0.13), radius: 1, y: -1)
                    .overlay {
                        if sync {
                            Image(systemName: "arrow.trianglehead.2.clockwise")
                                .font(.system(size: 16, weight: .bold)).foregroundStyle(ink(0x097EFF))
                        }
                    }
            }
    }
}

private func ink(_ rgb: Int) -> Color {
    Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
}

private func gloss(_ top: Int, _ bottom: Int) -> LinearGradient {
    LinearGradient(colors: [ink(top), ink(bottom)], startPoint: .topLeading, endPoint: .bottomTrailing)
}

struct WorkspaceTaskIcon: View {
    let task: RunnerTask
    var size: CGFloat = 32

    var body: some View {
        let (symbol, tint) = task.overviewIcon
        Image(systemName: symbol)
            .font(.system(size: size / 2, weight: .medium))
            .foregroundStyle(tint).frame(width: size, height: size)
            .background(tint.opacity(0.13), in: .rect(cornerRadius: AppTokens.radiusControl))
            .accessibilityHidden(true)
    }
}

private extension RunnerTask {
    var overviewIcon: (String, Color) {
        if launchMode == .login { return ("clock", .pink) }
        if port != nil || webURL != nil { return ("network", .purple) }
        if launchMode == .background { return ("square.stack.3d.up", .orange) }
        return ("chevron.left.forwardslash.chevron.right", .blue)
    }
}
