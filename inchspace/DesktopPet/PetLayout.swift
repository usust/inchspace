import CoreGraphics

/// The feet are measured in the source cell. The speaker and shadows sit on the 240 × 224 stage.
struct PetLayout {
    var scale: CGFloat = 1
    var feet: CGFloat = 202
    var shadowWidth: CGFloat = 88
    var speakerCompanionX: CGFloat = 91
    var speakerX: CGFloat = 176
    var speakerScale: CGFloat = 0.81
}

/// Coordinates are relative to the 192 × 208 cell, so the band follows the head at every pet size.
struct PetHeadsetFit {
    let x: CGFloat
    let top: CGFloat
    let width: CGFloat
    let height: CGFloat
    var tilt: Double = 0
}

extension PetCharacter {
    var layout: PetLayout {
        switch self {
        case .lingyin: .init(shadowWidth: 98, speakerX: 196)
        case .sakuya: .init(scale: 1.15, shadowWidth: 97, speakerX: 200)
        case .xiaocheng, .dyt, .luna, .jiajia, .mei, .reachy: .init(speakerX: 202)
        case .basstt: .init(scale: 1.15, shadowWidth: 97, speakerX: 192)
        case .woogi: .init(scale: 1.11, shadowWidth: 115, speakerX: 191)
        case .nyako, .iris, .aqua, .polin:
            .init(shadowWidth: 139, speakerCompanionX: 93, speakerX: 200, speakerScale: 0.9)
        case .lihua: .init(shadowWidth: 139, speakerCompanionX: 93, speakerX: 206, speakerScale: 0.8)
        case .robot: .init(scale: 1.85, feet: 193, shadowWidth: 119, speakerCompanionX: 110, speakerX: 196)
        case .rupet: .init(shadowWidth: 108, speakerX: 197)
        case .maltese, .golden:
            .init(feet: 190, shadowWidth: 139, speakerCompanionX: 92, speakerX: 196, speakerScale: 1)
        }
    }

    // Restore the raised hand from the original frame where it passes in front of an ear cup.
    func foregroundHand(for pose: PetPose) -> CGRect? {
        guard case .wave(let index) = pose, index == 1 || index == 2 || (self == .lingyin && index == 3) else { return nil }
        let second = index == 2
        switch self {
        case .lingyin:
            return second ? CGRect(x: 40, y: 78, width: 32, height: 31) : CGRect(x: 48, y: 96, width: 26, height: 26)
        case .nyako: return CGRect(x: second ? 27 : 40, y: second ? 72 : 86, width: 25, height: 28)
        case .sakuya: return CGRect(x: second ? 61 : 64, y: 96, width: 19, height: 20)
        case .xiaocheng: return CGRect(x: 51, y: second ? 76 : 68, width: 20, height: 22)
        case .dyt: return CGRect(x: 46, y: second ? 37 : 51, width: 22, height: 28)
        case .iris: return CGRect(x: second ? 56 : 36, y: 81, width: 30, height: 27)
        case .luna: return CGRect(x: 39, y: second ? 70 : 80, width: 23, height: 23)
        case .mei: return CGRect(x: second ? 42 : 54, y: 78, width: 19, height: 23)
        case .rupet: return CGRect(x: 31, y: second ? 43 : 48, width: 27, height: 30)
        case .maltese, .golden: return CGRect(x: 24, y: second ? 82 : 76, width: 32, height: 36)
        case .lihua: return CGRect(x: second ? 5 : 9, y: second ? 72 : 102, width: 34, height: 37)
        default: return nil
        }
    }
}

/// Anchor glasses to each portrait's eyes. These are cell coordinates before
/// the character-specific scale and the motion of the whole body are applied.
struct PetEyeFit {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    var tilt: Double = 0
}

/// Both sets of anchors use the same unscaled 192 × 208 artwork. Matching open and closed eyes
/// share a placement unless the illustration also moves the head during the blink.
struct PetFaceFit {
    let headphones: PetHeadsetFit
    let eyes: PetEyeFit

    init(head: (x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat),
         eyes: (x: CGFloat, y: CGFloat, width: CGFloat), tilt: Double = 0, eyeTilt: Double? = nil) {
        headphones = .init(x: head.x, top: head.top, width: head.width, height: head.height, tilt: tilt)
        self.eyes = .init(x: eyes.x, y: eyes.y, width: eyes.width, tilt: eyeTilt ?? tilt)
    }
}

extension PetCharacter {
    func face(for pose: PetPose) -> PetFaceFit {
        let raised = pose == .wave(1) || pose == .wave(2)
        switch self {
        case .lingyin:
            switch pose {
            case .idle, .wave: return .init(head: (96, 11, 105, 62), eyes: (96, 74, 70))
            case .crouch: return .init(head: (96, 23, 105, 62), eyes: (96, 86, 70))
            case .sit: return .init(head: (96, 30, 105, 56), eyes: (96, 86, 70))
            case .seatedBlink: return .init(head: (96, 30, 105, 61), eyes: (96, 91, 70))
            case .lean: return .init(head: (85, 56, 104, 66), eyes: (85, 122, 69))
            case .lie: return .init(head: (72, 87, 108, 68), eyes: (72, 157, 73))
            case .sleep: return .init(head: (72, 89, 108, 72), eyes: (72, 168, 73))
            }
        case .nyako:
            switch pose {
            case .idle, .wave: return .init(head: (raised ? 97 : 92, 28, 108, 69), eyes: (raised ? 97 : 93, 99, 72))
            case .crouch: return .init(head: (89, 29, 112, 76), eyes: (89, 109, 74))
            case .sit, .seatedBlink: return .init(head: (96, 39, 100, 69), eyes: (96, 110, 68))
            case .lean: return .init(head: (90, 53, 97, 65), eyes: (86, 120, 65))
            case .lie, .sleep: return .init(head: (81, 91, 100, 70), eyes: (81, 163, 68))
            }
        case .sakuya:
            switch pose {
            case .idle, .wave:
                return .init(head: (94, 46, 74, 38), eyes: (94, raised ? 88 : 85, 50), tilt: -5, eyeTilt: raised ? -9 : -4)
            case .crouch: return .init(head: (94, 64, 77, 43), eyes: (94, 108, 52), tilt: -5)
            case .sit, .seatedBlink: return .init(head: (95, 81, 76, 42), eyes: (95, 124, 52), tilt: -5)
            case .lean: return .init(head: (86, 104, 78, 45), eyes: (86, 151, 53), tilt: -5)
            case .lie, .sleep: return .init(head: (81, 124, 76, 42), eyes: (81, 167, 52), tilt: -5)
            }
        case .xiaocheng:
            switch pose {
            case .idle, .wave:
                return .init(head: (94, 10, 78, 45), eyes: (raised ? 89 : 93, raised ? 60 : 64, 52), tilt: -5, eyeTilt: -8)
            case .crouch: return .init(head: (95, 37, 83, 53), eyes: (94, 96, 57), tilt: -5)
            case .sit, .seatedBlink: return .init(head: (95, 62, 82, 51), eyes: (95, 118, 56), tilt: -5)
            case .lean: return .init(head: (82, 87, 83, 54), eyes: (82, 146, 57), tilt: -5)
            case .lie, .sleep: return .init(head: (76, 107, 80, 50), eyes: (76, 161, 55), tilt: -5)
            }
        case .dyt:
            switch pose {
            case .idle, .wave:
                let x: CGFloat = pose == .wave(2) ? 108 : 102
                return .init(head: (x, 4, 72, 48), eyes: (x + 3, 52, 52), tilt: pose == .wave(2) ? 19 : 8)
            case .crouch: return .init(head: (102, 25, 72, 48), eyes: (107, 73, 51), tilt: 5)
            case .sit, .seatedBlink: return .init(head: (96, 43, 69, 47), eyes: (99, 91, 49), tilt: 5)
            case .lean: return .init(head: (73, 76, 68, 43), eyes: (77, 119, 48), tilt: 5)
            case .lie, .sleep: return .init(head: (60, 117, 70, 47), eyes: (62, 164, 49), tilt: 5)
            }
        case .aqua:
            switch pose {
            case .idle, .wave: return .init(head: (94, 56, 89, 49), eyes: (95, 102, 57), tilt: -7, eyeTilt: 0)
            case .crouch: return .init(head: (98, 64, 89, 49), eyes: (99, 112, 57))
            case .sit, .seatedBlink: return .init(head: (94, 74, 86, 48), eyes: (95, 121, 55))
            case .lean: return .init(head: (88, 87, 83, 47), eyes: (88, 133, 53))
            case .lie, .sleep: return .init(head: (83, 109, 84, 48), eyes: (84, 155, 54))
            }
        case .iris:
            switch pose {
            case .idle, .wave: return .init(head: (94, 31, 66, 44), eyes: (94, 77, 44), tilt: -12, eyeTilt: -14)
            case .crouch: return .init(head: (94, 31, 66, 44), eyes: (94, 77, 44), tilt: -12)
            case .sit, .seatedBlink: return .init(head: (96, 29, 65, 44), eyes: (97, 74, 43), tilt: -12)
            case .lean: return .init(head: (97, 67, 67, 45), eyes: (97, 114, 44), tilt: -12)
            case .lie, .sleep: return .init(head: (98, 96, 67, 45), eyes: (98, 143, 44), tilt: -12)
            }
        case .luna:
            switch pose {
            case .idle, .wave: return .init(head: (95, 15, 98, 69), eyes: (96, 87, 66))
            case .crouch: return .init(head: (94, 33, 95, 70), eyes: (94, 106, 66))
            case .sit, .seatedBlink: return .init(head: (95, 52, 95, 73), eyes: (95, 127, 66))
            case .lean: return .init(head: (88, 75, 92, 66), eyes: (88, 143, 64))
            case .lie, .sleep: return .init(head: (81, 98, 95, 69), eyes: (81, 168, 66))
            }
        case .jiajia:
            switch pose {
            case .idle: return .init(head: (105, 21, 79, 54), eyes: (107, 82, 45))
            case .wave(let i):
                let x: CGFloat = i == 0 ? 94 : 91
                return .init(head: (x, 21, 79, 54), eyes: (x + 2, 82, 45))
            case .crouch: return .init(head: (100, 34, 79, 55), eyes: (101, 93, 56))
            case .sit, .seatedBlink: return .init(head: (97, 55, 78, 54), eyes: (98, 112, 56))
            case .lean: return .init(head: (94, 76, 77, 53), eyes: (95, 132, 56))
            case .lie, .sleep: return .init(head: (89, 96, 78, 54), eyes: (90, 154, 56))
            }
        case .mei:
            switch pose {
            case .idle, .wave: return .init(head: (94, 38, 77, 39), eyes: (raised ? 92 : 96, 81, 56), eyeTilt: -2)
            case .crouch: return .init(head: (96, 48, 73, 39), eyes: (96, 91, 54))
            case .sit, .seatedBlink: return .init(head: (96, 60, 70, 36), eyes: (96, 99, 51))
            case .lean: return .init(head: (84, 84, 69, 35), eyes: (84, 121, 50))
            case .lie, .sleep: return .init(head: (66, 114, 72, 37), eyes: (66, 153, 52))
            }
        case .basstt:
            switch pose {
            case .idle, .wave: return .init(head: (81, 45, 76, 37), eyes: (81, 82, 50))
            case .crouch: return .init(head: (83, 60, 76, 37), eyes: (83, 97, 50))
            case .sit, .seatedBlink: return .init(head: (83, 72, 71, 35), eyes: (83, 107, 46))
            case .lean: return .init(head: (78, 98, 75, 35), eyes: (78, 133, 49))
            case .lie, .sleep: return .init(head: (77, 131, 77, 38), eyes: (77, 169, 50))
            }
        case .rupet:
            switch pose {
            case .idle, .wave:
                let shift: CGFloat = switch pose {
                case .wave(1): 8
                case .wave(2): 11
                case .wave(3): 6
                default: 0
                }
                return .init(head: (96 + shift, 4, 98, 43), eyes: (96 + shift, 48, 68), tilt: Double(shift) * 0.65)
            case .crouch: return .init(head: (96, 24, 102, 47), eyes: (96, 73, 70))
            case .sit, .seatedBlink: return .init(head: (96, 40, 98, 44), eyes: (96, 84, 68))
            case .lean: return .init(head: (90, 71, 98, 43), eyes: (91, 114, 68))
            case .lie, .sleep: return .init(head: (85, 105, 98, 46), eyes: (85, 151, 68))
            }
        case .robot:
            switch pose {
            case .idle, .wave:
                let tilted = pose == .wave(2) || pose == .wave(3)
                return .init(head: (95, 101, 55, 20), eyes: (95, 120, 48), tilt: tilted ? 16 : 0)
            case .crouch: return .init(head: (95, 106, 55, 20), eyes: (95, 126, 48))
            case .sit, .seatedBlink: return .init(head: (95, 118, 53, 20), eyes: (95, 138, 48))
            case .lean: return .init(head: (94, 132, 53, 21), eyes: (94, 153, 48))
            case .lie, .sleep: return .init(head: (91, 147, 53, 23), eyes: (91, 170, 48))
            }
        case .reachy:
            switch pose {
            case .idle, .wave: return .init(head: (96, 78, 68, 31), eyes: (95, 110, 52), tilt: pose == .wave(3) ? 1 : 4)
            case .crouch: return .init(head: (95, 85, 68, 31), eyes: (94, 116, 52))
            case .sit, .seatedBlink: return .init(head: (96, 103, 66, 27), eyes: (95, 131, 54))
            case .lean: return .init(head: (96, 123, 65, 27), eyes: (95, 150, 54))
            case .lie, .sleep: return .init(head: (96, 145, 65, 27), eyes: (95, 173, 54))
            }
        case .maltese:
            switch pose {
            case .idle(let i):
                let top: CGFloat = i >= 3 ? 26 : (i == 0 ? 18 : 20)
                return .init(head: (94, top, 119, 52), eyes: (94, top + 43, 62))
            case .wave(let i):
                let x: CGFloat = i == 2 ? 103 : 100
                let top = CGFloat(21 + i * 2)
                return .init(head: (x, top, 119, 52), eyes: (x, top + 43, 62))
            case .crouch: return .init(head: (95, 28, 116, 52), eyes: (95, 74, 62))
            case .sit, .seatedBlink: return .init(head: (95, 38, 115, 52), eyes: (95, 83, 62))
            case .lean: return .init(head: (90, 51, 109, 52), eyes: (89, 104, 64))
            case .lie, .sleep: return .init(head: (83, 88, 115, 56), eyes: (81, 139, 62))
            }
        case .golden:
            switch pose {
            case .idle, .wave: return .init(head: (96, 17, 116, 54), eyes: (96, 59, 62))
            case .crouch: return .init(head: (95, 29, 115, 52), eyes: (95, 72, 62))
            case .sit, .seatedBlink: return .init(head: (95, 39, 115, 52), eyes: (95, 82, 62))
            case .lean: return .init(head: (84, 60, 115, 52), eyes: (80, 104, 62))
            case .lie, .sleep: return .init(head: (77, 89, 115, 54), eyes: (77, 137, 62))
            }
        case .lihua:
            switch pose {
            case .wave(1), .wave(3): return .init(head: (85, 21, 131, 61), eyes: (89, 82, 113))
            case .idle, .wave:
                let x: CGFloat = pose == .wave(2) ? 93 : 86
                return .init(head: (x, 21, 131, 61), eyes: (x + 4, 82, 113))
            case .crouch: return .init(head: (85, 19, 122, 58), eyes: (85, 77, 106))
            case .sit: return .init(head: (87, 19, 122, 58), eyes: (87, 77, 106))
            case .seatedBlink: return .init(head: (92, 19, 120, 62), eyes: (92, 86, 106))
            case .lean: return .init(head: (73, 54, 109, 56), eyes: (69, 113, 95))
            case .lie, .sleep: return .init(head: (71, 93, 118, 57), eyes: (71, 150, 104))
            }
        case .woogi:
            switch pose {
            case .idle, .wave:
                let tilted = pose == .wave(2)
                let x: CGFloat = tilted ? 94 : 90
                return .init(head: (x, tilted ? 68 : 63, 96, 44), eyes: (x, 106, 72), tilt: tilted ? -16 : 0)
            case .crouch: return .init(head: (91, 73, 96, 43), eyes: (91, 118, 72))
            case .sit, .seatedBlink: return .init(head: (90, 87, 96, 36), eyes: (90, 123, 76))
            case .lean: return .init(head: (86, 108, 96, 42), eyes: (86, 150, 76))
            case .lie, .sleep: return .init(head: (83, 124, 96, 40), eyes: (83, 164, 76))
            }
        case .polin:
            switch pose {
            case .idle, .wave:
                let shift: CGFloat = pose == .wave(1) ? 9 : (pose == .wave(2) ? -9 : 0)
                return .init(head: (96 + shift, shift == 0 ? 1 : 8, 148, 82), eyes: (94 + shift, 89, 100))
            case .crouch: return .init(head: (96, 17, 148, 83), eyes: (96, 100, 100))
            case .sit, .seatedBlink: return .init(head: (96, 36, 140, 74), eyes: (96, 110, 100))
            case .lean: return .init(head: (96, 53, 146, 79), eyes: (96, 133, 100))
            case .lie, .sleep: return .init(head: (96, 81, 153, 76), eyes: (96, 162, 104))
            }
        }
    }
}
