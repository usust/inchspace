import AppKit
import ImageIO
import SwiftUI

/// Cell order is stable across the 10-, 15- and 16-frame formats. Playback order is independent.
enum PetPose: Hashable {
    case idle(Int), wave(Int)
    case crouch, sit, seatedBlink, lie, sleep, lean

    static let standard = (0..<6).map(Self.idle) + (0..<4).map(Self.wave)
    static let resting: [Self] = [.crouch, .sit, .seatedBlink, .lie, .sleep, .lean]
    static let all = standard + resting
    private static let sheets = NSCache<NSString, PetFrameSheet>()

    var isProne: Bool { self == .lie || self == .sleep }

    var isIdle: Bool {
        if case .idle = self { return true }
        return false
    }

    /// A character change can happen while a transition is still on screen.
    func available(supportsRest: Bool, supportsLean: Bool) -> Self {
        if !supportsRest && Self.resting.contains(self) { return .idle(0) }
        if !supportsLean && self == .lean { return .sit }
        return self
    }

    static func supportsRest(for character: PetCharacter) -> Bool {
        sheet(for: character)?.supportsRest == true
    }

    func image(for character: PetCharacter) -> CGImage? {
        guard let index = Self.all.firstIndex(of: self), let sheet = Self.sheet(for: character) else { return nil }
        return sheet.frame(index)
    }

    fileprivate static func sheet(for character: PetCharacter) -> PetFrameSheet? {
        let key = character.rawValue as NSString
        if let cached = sheets.object(forKey: key) { return cached }
        // Decode on first use. The desktop panel only needs its own character, even on relaunch.
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let data = NSDataAsset(name: character.assetName)?.data,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
        let sheet = PetFrameSheet(image)
        guard sheet.frame(0) != nil else { return nil }
        sheets.setObject(sheet, forKey: key, cost: image.bytesPerRow * image.height)
        return sheet
    }
}

extension PetPosture {
    var pose: PetPose {
        switch self {
        case .automatic: .idle(0)
        case .sit: .sit
        case .lie: .lie
        case .sleep: .sleep
        }
    }

    /// The caller displays the destination after these intermediate frames.
    func intermediateFrames(from frame: PetPose, supportsLean: Bool = true) -> [PetPose] {
        let path: [PetPose] = [.idle(0), .crouch, .sit, .lean, .lie, .sleep]
        let origin: PetPose = switch frame {
        case .idle, .wave: .idle(0)
        case .seatedBlink: .sit
        default: frame
        }
        guard let start = path.firstIndex(of: origin), let end = path.firstIndex(of: pose), start != end else { return [] }
        let step = end > start ? 1 : -1
        return stride(from: start + step, to: end, by: step).map { path[$0] }.filter { supportsLean || $0 != .lean }
    }

    /// Settle on the ground before closing the eyes. On waking, look up briefly before rising.
    func pause(at frame: PetPose) -> Int {
        switch frame {
        case .crouch: 105
        case .sit: 140
        case .lean: 130
        case .lie: self == .sleep ? 320 : 180
        default: 0
        }
    }
}

struct PetSprite: View {
    let character: PetCharacter
    let accessory: PetOutputKind
    let greeting: Int
    var mood: PetMood = .normal
    var sink: PetAlertSink? = nil
    var restingChanged: ((Bool) -> Void)?

    var body: some View {
        if let sink {
            PetStyledSprite(source: self, sink: sink, style: sink.style)
        } else {
            PetAnimator(character: character, accessory: accessory, greeting: greeting, mood: mood, restingChanged: restingChanged)
        }
    }
}

private struct PetStyledSprite: View {
    let source: PetSprite
    @ObservedObject var sink: PetAlertSink
    @ObservedObject var style: PetStyleStore

    var body: some View {
        let kinds = sink.enabled
        let custom = kinds.contains(.customPet) ? style.custom : nil
        PetAnimator(character: style.builtIn(source.character, kinds: kinds), accessory: source.accessory,
                    greeting: source.greeting, mood: source.mood, outfit: style.outfit(kinds: kinds), custom: custom,
                    restingChanged: source.restingChanged)
    }
}

private struct PetAnimator: View {
    let character: PetCharacter
    let accessory: PetOutputKind
    let greeting: Int
    let mood: PetMood
    var outfit = PetOutfit()
    var custom: PetCustomImage?
    var restingChanged: ((Bool) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pose = PetPose.idle(0)
    @State private var lastGreeting = 0
    @State private var accent = false
    @State private var idleAction: PetIdleAction?
    @State private var lifted = false

    var body: some View {
        let expression = Expression(mood: mood, reduced: reduceMotion, personality: outfit.personality)
        let playback = Playback(character: character, custom: custom?.record.id, greeting: greeting,
                                reduced: reduceMotion, personality: outfit.personality)
        let builtIn = custom == nil ? PetPose.sheet(for: character) : nil
        let supportsRest = custom?.supportsRest ?? builtIn?.supportsRest ?? false
        let supportsLean = custom?.supportsLean ?? builtIn?.supportsLean ?? false
        let random = outfit.randomIdle && mood == .normal && !reduceMotion && (!supportsRest || outfit.posture == .automatic)
        let action = random ? idleAction : nil
        let stance = outfit.posture.resolved(supportsRest: supportsRest, mood: mood, action: action)
        let sequence = PlaybackSequence(playback: playback, stance: stance, supportsLean: supportsLean)
        let current = pose.available(supportsRest: supportsRest, supportsLean: supportsLean)
        let resting = PetPose.resting.contains(current)
        let raised = current.isIdle && (mood == .approval || (action == .stretch && lifted))
        PetPortrait(character: character, accessory: mood == .focus && accessory != .unknown ? .headphones : accessory,
                    pose: raised ? .wave(2) : current, mood: mood, accent: action == nil ? accent : lifted,
                    outfit: outfit, custom: custom, idleAction: action)
            .animation(reduceMotion ? nil : AppMotion.feedback, value: accessory)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: mood)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: action)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: custom?.record.animated == false ? current : nil)
            .onChange(of: resting, initial: true) { restingChanged?($1) }
            .task(id: expression) { try? await express() }
            .task(id: sequence) { try? await play(sequence, supportsRest: supportsRest) }
            .task(id: random ? playback : nil) { try? await rest(enabled: random, supportsRest: supportsRest) }
    }

    private struct Expression: Equatable {
        let mood: PetMood
        let reduced: Bool
        let personality: PetPersonality?
    }

    private struct Playback: Equatable {
        let character: PetCharacter
        let custom: UUID?
        let greeting: Int
        let reduced: Bool
        let personality: PetPersonality?
    }

    private struct PlaybackSequence: Equatable {
        let playback: Playback
        let stance: PetPosture
        let supportsLean: Bool
    }

    private func express() async throws {
        accent = false
        guard !reduceMotion, mood != .normal else { return }
        let beat: Double = switch mood {
        case .music, .playful: 0.38
        case .working, .hot: 0.25
        case .focus, .idle, .night: 0.85
        default: 0.52
        }
        let tempo = beat * (outfit.personality?.tempo ?? 1)
        while !Task.isCancelled {
            withAnimation(.easeInOut(duration: tempo)) { accent = true }
            try await Task.sleep(for: .seconds(tempo))
            withAnimation(.easeInOut(duration: tempo)) { accent = false }
            let pause: Double = switch mood {
            case .music, .playful, .working, .hot: tempo
            case .thinking, .sweating, .transfer: tempo * 2
            case .idle: 3
            case .night: 28
            default: 0
            }
            guard pause > 0 else { return }
            try await Task.sleep(for: .seconds(pause))
        }
    }

    private func rest(enabled: Bool, supportsRest: Bool) async throws {
        idleAction = nil
        lifted = false
        guard enabled, !reduceMotion else { return }
        while !Task.isCancelled {
            let wait = Int.random(in: outfit.personality?.idleInterval ?? 45...100)
            try await Task.sleep(for: .seconds(wait))
            var choices = PetIdleAction.allCases.filter { supportsRest || $0.posture == .automatic }
            if let preference = outfit.personality?.preference { choices += [preference, preference] }
            guard let choice = choices.randomElement() else { return }
            idleAction = choice
            if choice.posture != .automatic {
                try await Task.sleep(for: .seconds(10))
            } else {
                for _ in 0..<2 {
                    withAnimation(.easeInOut(duration: 0.85)) { lifted = true }
                    try await Task.sleep(for: .seconds(1.5))
                    withAnimation(.easeInOut(duration: 0.85)) { lifted = false }
                    try await Task.sleep(for: .seconds(1))
                }
            }
            idleAction = nil
        }
    }

    private func move(to stance: PetPosture, speed: Double, supportsLean: Bool) async throws {
        // Each step replaces the drawing immediately. Only the outer transform and shadow ease into place.
        for frame in stance.intermediateFrames(from: pose, supportsLean: supportsLean) {
            try Task.checkCancellation()
            let duration = Double(stance.pause(at: frame)) / 1000 * speed
            withAnimation(.easeInOut(duration: min(duration, 0.16))) { pose = frame }
            try await Task.sleep(for: .seconds(duration))
        }
        try Task.checkCancellation()
        withAnimation(.easeOut(duration: 0.14 * speed)) { pose = stance.pose }
    }

    private func play(_ sequence: PlaybackSequence, supportsRest: Bool) async throws {
        try Task.checkCancellation()
        let speed = outfit.personality?.tempo ?? 1
        pose = pose.available(supportsRest: supportsRest, supportsLean: sequence.supportsLean)
        if greeting != lastGreeting {
            if !reduceMotion { try await move(to: .automatic, speed: speed, supportsLean: sequence.supportsLean) }
            // Clearing a random rest can restart playback mid-rise. Consume the tap only once we can wave.
            try Task.checkCancellation()
            lastGreeting = greeting
            let frames = character == .jiajia && custom == nil ? [0, 1, 2, 3, 3, 3] : [0, 1, 2, 1, 2, 3]
            for index in reduceMotion ? [2] : frames {
                pose = .wave(index)
                try await Task.sleep(for: .milliseconds(reduceMotion ? 700 : Int(150 * speed)))
            }
        }
        guard !reduceMotion else {
            pose = sequence.stance.pose
            return
        }
        try await move(to: sequence.stance, speed: speed, supportsLean: sequence.supportsLean)
        guard sequence.stance != .sleep else { return }
        if sequence.stance != .automatic {
            let seated = sequence.stance == .sit
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds((seated ? 3.1 : 3.8) * speed))
                pose = seated ? .seatedBlink : .sleep
                try await Task.sleep(for: .milliseconds(seated ? 180 : 1800))
                pose = sequence.stance.pose
            }
            return
        }
        guard custom?.record.animated != false else { return }
        // Skip frames where either dog turns its back, and keep blinks brief.
        let idle: [(Int, Int)] = switch custom == nil ? character : nil {
        case .maltese: [(0, 1700), (1, 350), (2, 1100), (4, 320), (5, 750), (4, 240), (2, 500)]
        case .golden: [(0, 1600), (1, 450), (4, 800), (1, 350)]
        case .polin, .rupet: [(0, 1200), (1, 320), (2, 850), (3, 150), (4, 350), (5, 1400)]
        case .lihua: [(0, 1400), (1, 240), (2, 340), (3, 460), (4, 180), (5, 800)]
        case .basstt: [(0, 550), (1, 260), (2, 150), (3, 260), (4, 550), (5, 260)]
        default: [(0, 1650), (1, 420), (2, 140), (3, 140), (4, 420), (5, 1300)]
        }
        while !Task.isCancelled {
            for (index, duration) in idle {
                pose = .idle(index)
                let wait = duration <= 200 ? duration : Int(Double(duration) * speed)
                try await Task.sleep(for: .milliseconds(wait))
            }
        }
    }
}

/// Fit the illustration and its accessories to one coordinate system at every desktop and preview size.
struct PetPortrait: View {
    let character: PetCharacter
    var accessory: PetOutputKind = .unknown
    var pose: PetPose = .idle(0)
    var mood: PetMood = .normal
    var accent = false
    var outfit = PetOutfit()
    var custom: PetCustomImage?
    var idleAction: PetIdleAction?

    var body: some View {
        GeometryReader { proxy in
            let scale = min(proxy.size.width / 240, proxy.size.height / 224)
            artwork.frame(width: 240, height: 224)
                .scaleEffect(scale).position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
    }

    private var artwork: some View {
        let layout = custom == nil ? character.layout : PetLayout(shadowWidth: 130, speakerCompanionX: 94, speakerX: 196)
        // Leave space for the longer silhouette as the pet leans forward. Iris's console stays fixed.
        let spread: CGFloat = (custom == nil && character == .iris) ? 0 : (pose.isProne ? 1 : pose == .lean ? 0.6 : 0)
        let x = accessory == .speaker ? layout.speakerCompanionX + (90 - layout.speakerCompanionX) * spread : 120
        let rainy = outfit.sky == .rain
        let padding: CGFloat = outfit.holiday == nil ? 0 : 0.13
        let room: CGFloat = rainy ? 0.78 : accessory == .speaker ? 1 - spread * 0.12 : 1
        let scale = layout.scale * (room - padding)
        let shadow = layout.shadowWidth + (160 - layout.shadowWidth) * spread
        let y = 210 - (layout.feet - 104) * scale
        let face = custom == nil ? character.face(for: pose) : customFace
        let fit = face.headphones
        let frame = if let custom { custom.frame(PetPose.all.firstIndex(of: pose) ?? 0) } else { pose.image(for: character) }
        return ZStack {
            Ellipse().fill(.black.opacity(0.18)).frame(width: shadow * (room - padding), height: 14)
                .blur(radius: 4).position(x: x, y: 209)
            if rainy { PetUmbrella().position(x: max(106, x), y: 92) }
            if let image = frame {
                // Replace the pixels immediately, including the matching hand mask. Only the
                // outer position, angle and lift should interpolate during a sway.
                let sprite = Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    .contentTransition(.identity)
                sprite
                    .frame(width: 192, height: 208)
                    .overlay {
                        if accessory == .headphones {
                            PetHeadphones(fit: fit)
                        }
                        if outfit.sky == .sun { PetSunglasses(fit: face.eyes) }
                        if let holiday = outfit.holiday {
                            let size = min(68, max(42, fit.width * 0.74))
                            PetHolidayHat(holiday: holiday)
                                .frame(width: size, height: size * 0.78)
                                .rotationEffect(.degrees(-12 + fit.tilt))
                                .position(x: fit.x - fit.width * 0.15, y: fit.top - size * 0.19)
                        }
                        if custom == nil, accessory == .headphones || outfit.sky == .sun,
                           let hand = character.foregroundHand(for: pose) {
                            sprite.mask {
                                Ellipse().frame(width: hand.width, height: hand.height)
                                    .position(x: hand.midX, y: hand.midY)
                            }.transition(.identity)
                        }
                    }
                    .transaction(value: pose) { $0.animation = nil }
                    .rotationEffect(.degrees(tilt), anchor: UnitPoint(x: 0.5, y: layout.feet / 208))
                    .scaleEffect(scale)
                    .offset(y: lift).position(x: x, y: y)
            } else {
                Image(systemName: "pawprint.fill").font(.system(size: 120)).foregroundStyle(.orange)
            }
            if accessory == .speaker {
                let speakerScale = layout.speakerScale + (0.8 - layout.speakerScale) * spread
                let speakerX = layout.speakerX + (206 - layout.speakerX) * spread
                PetSpeaker().scaleEffect(speakerScale)
                    .position(x: speakerX, y: 212 - 46 * speakerScale)
            }
            PetActionProps(mood: mood, action: idleAction, accent: accent, center: x)
            if pose == .sleep, outfit.posture == .sleep, mood != .idle {
                // Keep a selected nap distinct from a blink, even with sunglasses on.
                Image(systemName: "zzz")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.indigo)
                    .shadow(color: .white, radius: 2)
                    .position(x: x + 52, y: min(112, y + (fit.top - 104) * scale - 32))
            }
            if let badge = mood.badge {
                Image(systemName: badge.symbol)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(badge.color).frame(width: 43, height: 43)
                    .background(.white, in: Circle()).overlay(Circle().stroke(ink, lineWidth: 3))
                    .shadow(color: .black.opacity(0.17), radius: 2, y: 3)
                    .rotationEffect(.degrees(mood == .alarm && accent ? 15 : -8))
                    .position(x: 209, y: accent ? 32 : 41)
            }
        }
    }

    private var customFace: PetFaceFit {
        let top: CGFloat = switch pose {
        case .crouch: 30
        case .sit, .seatedBlink: 43
        case .lean: 65
        case .lie, .sleep: 90
        default: 19
        }
        let x: CGFloat = pose.isProne ? 79 : pose == .lean ? 87 : 96
        return .init(head: (x, top, 112, 59), eyes: (x, top + 60, 80))
    }

    private var tilt: Double {
        if pose == .lean { return character == .iris || character == .reachy ? 0 : -1.2 }
        if pose.isProne || pose == .crouch { return 0 }
        if pose == .sit || pose == .seatedBlink { return mood == .music ? (accent ? -2 : 2) : 0 }
        if idleAction == .stretch { return accent ? -7 : 4 }
        if custom?.record.animated == false, case .wave(let i) = pose { return i == 2 ? -6 : 4 }
        return switch mood {
        case .music: accent ? -5 : 5
        case .idle, .failure: accent ? -9 : -5
        case .night: accent ? 9 : 0
        case .playful: accent ? 8 : -5
        case .thinking, .heart: accent ? 7 : 3
        case .working, .transfer: accent ? 2 : -1
        default: 0
        }
    }

    private var lift: CGFloat {
        if PetPose.resting.contains(pose) { return 0 }
        if idleAction == .stretch { return accent ? -10 : 1 }
        if custom?.record.animated == false, case .wave(let i) = pose { return i == 2 ? -8 : 0 }
        return switch mood {
        case .success, .playful: accent ? -10 : 0
        case .failure, .idle: accent ? 9 : 4
        case .music, .night, .heart, .approval: accent ? -5 : 0
        case .working, .transfer, .sweating: accent ? 3 : 0
        default: 0
        }
    }
}

private extension PetMood {
    var badge: (symbol: String, color: Color)? {
        switch self {
        case .normal: nil
        case .letter: ("envelope.fill", .blue)
        case .parcel: ("shippingbox.fill", .brown)
        case .alarm: ("alarm.fill", .orange)
        case .success: ("checkmark", .green)
        case .failure: ("exclamationmark", .red)
        case .charging: ("bolt.fill", .green)
        case .offline: ("questionmark", .orange)
        case .busy: ("drop.fill", .blue)
        case .music: ("music.note", .purple)
        case .idle: ("zzz", .indigo)
        case .night: ("moon.stars.fill", .indigo)
        case .thinking: ("ellipsis", .indigo)
        case .working: ("chevron.left.forwardslash.chevron.right", .blue)
        case .hot: ("thermometer.sun.fill", .orange)
        case .sweating: ("gauge.with.dots.needle.100percent", .orange)
        case .transfer: ("arrow.up.arrow.down", .teal)
        case .approval: ("hand.raised.fill", .orange)
        case .heart: ("heart.fill", .pink)
        case .playful: ("sparkles", .orange)
        case .focus: ("scope", .indigo)
        case .breakTime: ("cup.and.saucer.fill", .brown)
        }
    }
}

private let ink = Color(red: 0.065, green: 0.09, blue: 0.19)
private let shell = LinearGradient(colors: [Color(red: 0.51, green: 0.93, blue: 1), .cyan, .blue],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)

private struct PetHeadphones: View {
    let fit: PetHeadsetFit

    var body: some View {
        let scale = min(1, fit.width / 119)
        headset.frame(width: fit.width / scale, height: fit.height / scale)
            .scaleEffect(scale)
            .rotationEffect(.degrees(fit.tilt))
            .position(x: fit.x, y: fit.top + fit.height / 2)
    }

    private var headset: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            let band = Path { path in
                path.move(to: CGPoint(x: 0, y: h))
                path.addCurve(to: CGPoint(x: w / 2, y: 0), control1: CGPoint(x: 0, y: h * 0.38), control2: CGPoint(x: w * 0.17, y: 0))
                path.addCurve(to: CGPoint(x: w, y: h), control1: CGPoint(x: w * 0.83, y: 0), control2: CGPoint(x: w, y: h * 0.38))
            }
            band.stroke(ink, lineWidth: 17)
            band.stroke(shell, lineWidth: 8)
            ForEach([-1, 1], id: \.self) { side in
                let direction = CGFloat(side)
                ZStack {
                    Capsule().fill(ink).frame(width: 32, height: 54)
                    Capsule().fill(shell).overlay(Capsule().strokeBorder(ink, lineWidth: 4))
                        .frame(width: 24, height: 44).offset(x: direction * 10)
                    Capsule().fill(.white.opacity(0.85)).frame(width: 4, height: 15).offset(x: direction * 10, y: -6)
                }
                .rotationEffect(.degrees(Double(-side) * 8))
                .position(x: side < 0 ? 0 : w, y: h)
            }
        }
    }
}

private struct PetSpeaker: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 15).fill(.blue.gradient)
                .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(ink, lineWidth: 5))
                .frame(width: 75, height: 92).offset(x: 4)
            RoundedRectangle(cornerRadius: 14).fill(shell)
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(ink, lineWidth: 5))
                .frame(width: 65, height: 92)
            VStack(spacing: 6) {
                Circle().fill(ink).frame(width: 18, height: 18)
                    .overlay(Circle().fill(.white).frame(width: 7))
                Circle().fill(ink).frame(width: 44, height: 44)
                    .overlay(Circle().strokeBorder(.white.opacity(0.45), lineWidth: 2).padding(5))
                    .overlay(Circle().fill(.white.gradient).frame(width: 15))
            }
        }
        .shadow(color: .black.opacity(0.18), radius: 3, y: 3)
    }
}
