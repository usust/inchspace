import SwiftUI

private let outline = Color(red: 0.08, green: 0.10, blue: 0.20)
private let gold = Color(red: 1, green: 0.78, blue: 0.22)
private let vermilion = Color(red: 0.96, green: 0.18, blue: 0.24)

struct PetSunglasses: View {
    let fit: PetEyeFit

    var body: some View {
        ZStack {
            Capsule().fill(outline).frame(width: 100, height: 6).offset(y: -8)
            ForEach([-1, 1], id: \.self) { side in
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(colors: [.indigo, outline, .black], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(outline, lineWidth: 4))
                    .overlay {
                        HStack(spacing: 4) {
                            Capsule().fill(.white.opacity(0.85)).frame(width: 4, height: 17)
                            Capsule().fill(.white.opacity(0.50)).frame(width: 3, height: 10)
                        }.rotationEffect(.degrees(34)).offset(x: -5, y: -3)
                    }
                    .frame(width: 43, height: 34)
                    .rotationEffect(.degrees(-6 * Double(side))).offset(x: 25 * CGFloat(side))
            }
        }
        .frame(width: 100, height: 40)
        .scaleEffect(fit.width / 100)
        .rotationEffect(.degrees(fit.tilt))
        .position(x: fit.x, y: fit.y)
    }
}

struct PetUmbrella: View {
    var body: some View {
        Canvas { context, _ in
            let shaft = Path { path in
                path.move(to: CGPoint(x: 96, y: 5))
                path.addLine(to: CGPoint(x: 157, y: 149))
                path.addCurve(to: CGPoint(x: 132, y: 158), control1: CGPoint(x: 165, y: 168), control2: CGPoint(x: 139, y: 176))
            }
            context.stroke(shaft, with: .color(outline), style: .init(lineWidth: 11, lineCap: .round))
            context.stroke(shaft, with: .color(gold), style: .init(lineWidth: 5, lineCap: .round))
            let canopy = Path { path in
                path.move(to: CGPoint(x: 5, y: 58))
                path.addCurve(to: CGPoint(x: 195, y: 58), control1: CGPoint(x: 27, y: -6), control2: CGPoint(x: 173, y: -6))
                for n in (0..<4).reversed() {
                    let x = 5 + CGFloat(n) * 47.5
                    path.addQuadCurve(to: CGPoint(x: x, y: 58), control: CGPoint(x: x + 24, y: 40))
                }
                path.closeSubpath()
            }
            context.fill(canopy, with: .linearGradient(Gradient(colors: [.cyan, .blue]), startPoint: CGPoint(x: 80, y: 12), endPoint: CGPoint(x: 100, y: 61)))
            let panel = Path { path in
                path.move(to: CGPoint(x: 100, y: 10))
                path.addQuadCurve(to: CGPoint(x: 147.5, y: 58), control: CGPoint(x: 140, y: 11))
                path.addQuadCurve(to: CGPoint(x: 100, y: 58), control: CGPoint(x: 124, y: 40))
                path.addQuadCurve(to: CGPoint(x: 52.5, y: 58), control: CGPoint(x: 76, y: 40))
                path.addQuadCurve(to: CGPoint(x: 100, y: 10), control: CGPoint(x: 62, y: 11))
            }
            context.fill(panel, with: .color(.mint))
            context.stroke(panel, with: .color(outline), lineWidth: 3)
            context.stroke(canopy, with: .color(outline), style: .init(lineWidth: 5, lineJoin: .round))
            context.fill(Path(ellipseIn: CGRect(x: 68, y: 28, width: 12, height: 7)), with: .color(.white.opacity(0.75)))
        }
        .frame(width: 200, height: 174)
        .rotationEffect(.degrees(-4))
    }
}

struct PetHolidayHat: View {
    let holiday: PetHoliday
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 80, y: size.height / 62)
            let party = holiday == .birthday
            let spring = holiday == .springFestival
            let crown = Path { path in
                path.move(to: CGPoint(x: 8, y: 50))
                if party {
                    path.addLine(to: CGPoint(x: 40, y: 4))
                    path.addLine(to: CGPoint(x: 72, y: 50))
                } else if spring {
                    path.addCurve(to: CGPoint(x: 72, y: 50), control1: CGPoint(x: 4, y: 0), control2: CGPoint(x: 76, y: 0))
                } else {
                    path.addCurve(to: CGPoint(x: 74, y: 21), control1: CGPoint(x: 23, y: -6), control2: CGPoint(x: 31, y: 4))
                    path.addQuadCurve(to: CGPoint(x: 72, y: 50), control: CGPoint(x: 53, y: 18))
                }
                path.closeSubpath()
            }
            context.fill(crown, with: .color(party ? .pink : vermilion))
            context.stroke(crown, with: .color(outline), style: .init(lineWidth: 4, lineJoin: .round))
            if party {
                for point in [CGPoint(x: 31, y: 33), CGPoint(x: 43, y: 23), CGPoint(x: 50, y: 39)] {
                    context.fill(Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)), with: .color(gold))
                }
            }
            let brim = Path(roundedRect: CGRect(x: 4, y: 45, width: 72, height: 15), cornerRadius: 7)
            context.fill(brim, with: .color(spring ? outline : .white))
            context.stroke(brim, with: .color(outline), lineWidth: 4)
            let tip = spring ? CGPoint(x: 40, y: 10) : party ? CGPoint(x: 40, y: 6) : CGPoint(x: 73, y: 20)
            let pom = Path(ellipseIn: CGRect(x: tip.x - 8, y: tip.y - 8, width: 16, height: 16))
            context.fill(pom, with: .color(spring || party ? gold : .white))
            context.stroke(pom, with: .color(outline), lineWidth: 4)
            if spring {
                context.fill(Path(ellipseIn: CGRect(x: 29, y: 35, width: 22, height: 22)), with: .color(gold))
                context.fill(Path(CGRect(x: 36, y: 42, width: 8, height: 8)), with: .color(vermilion))
            }
        }
    }
}

struct PetActionProps: View {
    let mood: PetMood
    let action: PetIdleAction?
    let accent: Bool
    let center: CGFloat

    var body: some View {
        ZStack {
            if action == .reading {
                book.position(x: center, y: accent ? 166 : 175)
            } else if action == .coffee || mood == .breakTime {
                cup.rotationEffect(.degrees(accent ? -9 : 0)).position(x: center - 25, y: accent ? 139 : 177)
            } else if action == .stretch {
                symbol("sparkles", .yellow, 37).position(x: 200, y: accent ? 36 : 60)
            }
            switch mood {
            case .working: keyboard.position(x: center, y: accent ? 188 : 191)
            case .transfer: parcel.position(x: center, y: accent ? 170 : 179)
            case .hot: fan.position(x: center - 55, y: 174)
            case .heart, .success, .playful:
                let loving = mood == .heart
                let mark = loving ? "heart.fill" : "sparkles"
                symbol(mark, loving ? .pink : gold, 32)
                    .rotationEffect(.degrees(-15)).position(x: 32, y: accent ? 32 : 52)
                symbol(mark, loving ? .red : .orange, 19)
                    .rotationEffect(.degrees(12)).position(x: 65, y: accent ? 15 : 30)
            case .sweating, .busy, .failure:
                symbol("drop.fill", .cyan, 26).position(x: 33, y: accent ? 77 : 55)
                symbol("drop.fill", .blue, 17).position(x: 16, y: accent ? 49 : 34)
            case .thinking:
                Circle().fill(.white).overlay(Circle().stroke(outline, lineWidth: 2))
                    .frame(width: 14, height: 14).position(x: 187, y: accent ? 59 : 66)
                Circle().fill(.white).overlay(Circle().stroke(outline, lineWidth: 2))
                    .frame(width: 8, height: 8).position(x: 174, y: accent ? 69 : 76)
            default: EmptyView()
            }
        }
    }

    private func symbol(_ name: String, _ color: Color, _ size: CGFloat) -> some View {
        ZStack {
            Image(systemName: name).font(.system(size: size + 5, weight: .black)).foregroundStyle(outline)
            Image(systemName: name).font(.system(size: size, weight: .bold)).foregroundStyle(color)
        }
    }

    private var book: some View {
        HStack(spacing: -1) {
            ForEach([-1, 1], id: \.self) { side in
                RoundedRectangle(cornerRadius: 6).fill(.white)
                    .overlay(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 4).fill(.teal.gradient).frame(height: 42)
                            .overlay { Image(systemName: side < 0 ? "leaf.fill" : "star.fill").foregroundStyle(.white) }
                    }
                    .frame(width: 47, height: 49)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(outline, lineWidth: 4))
                    .rotationEffect(.degrees(Double(side) * (accent ? -14 : -8)), anchor: side < 0 ? .trailing : .leading)
            }
        }
    }

    private var cup: some View {
        ZStack {
            Circle().stroke(outline, lineWidth: 8).frame(width: 24, height: 24).offset(x: 26)
            Circle().stroke(.white, lineWidth: 3).frame(width: 24, height: 24).offset(x: 26)
            RoundedRectangle(cornerRadius: 12).fill(.white.gradient)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(outline, lineWidth: 4)).frame(width: 51, height: 42)
            Ellipse().fill(.brown).overlay(Ellipse().stroke(outline, lineWidth: 3)).frame(width: 48, height: 13).offset(y: -16)
            Image(systemName: "heart.fill").font(.system(size: 17)).foregroundStyle(.pink).offset(y: 4)
            Image(systemName: "wind").font(.system(size: 22, weight: .bold)).foregroundStyle(.gray).rotationEffect(.degrees(-90))
                .offset(y: accent ? -38 : -34)
        }
    }

    private var keyboard: some View {
        VStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(0..<8, id: \.self) { key in
                        RoundedRectangle(cornerRadius: 2).fill((key + row) % 3 == 0 ? .cyan : .white)
                            .frame(width: 9, height: 7)
                    }
                }
            }
            Capsule().fill(.white).frame(width: 44, height: 5)
        }
        .padding(7).background(outline, in: .rect(cornerRadius: 8))
        .overlay(alignment: .top) {
            ForEach([-1, 1], id: \.self) { side in
                Capsule().fill(.white).overlay(Capsule().stroke(outline, lineWidth: 3))
                    .frame(width: 23, height: 16).offset(x: CGFloat(side) * 27, y: accent == (side < 0) ? -4 : -15)
            }
        }
    }

    private var parcel: some View {
        RoundedRectangle(cornerRadius: 6).fill(.brown.gradient)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(outline, lineWidth: 4))
            .frame(width: 73, height: 54)
            .overlay(alignment: .top) { Rectangle().fill(gold).frame(width: 15, height: 19) }
            .overlay(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 3).fill(.white).frame(width: 27, height: 15)
                    .overlay { Image(systemName: "arrow.right").font(.system(size: 12, weight: .black)).foregroundStyle(outline) }
                    .padding(7)
            }
    }

    private var fan: some View {
        ZStack {
            Capsule().fill(outline).frame(width: 48, height: 11).offset(y: 31)
            Capsule().fill(outline).frame(width: 14, height: 30).offset(y: 19)
            Circle().fill(.white).overlay(Circle().stroke(outline, lineWidth: 4)).frame(width: 55, height: 55)
            Image(systemName: "fanblades.fill").font(.system(size: 43, weight: .medium)).foregroundStyle(.cyan.gradient)
                .rotationEffect(.degrees(accent ? 110 : 0))
            Circle().fill(outline).frame(width: 11, height: 11)
        }
    }
}
