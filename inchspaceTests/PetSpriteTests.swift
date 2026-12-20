import AppKit
import SwiftUI
import XCTest
@testable import inchspace

@MainActor
final class PetSpriteTests: XCTestCase {
    func testGalleryCategoriesCoverEachCharacterOnceAndKeepSourcesAvailable() throws {
        let all = PetCharacter.characters(in: nil)
        let groups = PetCategory.allCases.map { PetCharacter.characters(in: $0) }
        XCTAssertTrue(groups.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(groups.flatMap { $0 }, all)
        XCTAssertTrue(PetCharacter.characters(in: .anime).contains(.nyako))
        XCTAssertTrue(PetCharacter.characters(in: .robot).contains(.reachy))
        XCTAssertTrue(PetCharacter.characters(in: .companion).contains(.maltese))
        XCTAssertEqual(Set(all.map(\.title)).count, all.count)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "DesktopPetLicenses", withExtension: "txt"))
        let notices = try String(contentsOf: url, encoding: .utf8)
        for character in all {
            if let url = character.details.source {
                XCTAssertTrue(notices.contains(url.absoluteString), character.title)
            } else {
                XCTAssertEqual(character, .lingyin)
                XCTAssertTrue(notices.contains(character.title))
            }
        }
    }

    func testAllIdleAndWavingFramesAreBundledAndNonempty() throws {
        var portraits = Set<Data>()
        for character in PetCharacter.allCases {
            var frames = Set<Data>()
            for pose in PetPose.standard {
                let frame = try XCTUnwrap(pose.image(for: character), "\(character) · \(pose)")
                XCTAssertTrue(frame === pose.image(for: character))
                XCTAssertEqual(frame.width, 192)
                XCTAssertEqual(frame.height, 208)
                let data = try XCTUnwrap(frame.dataProvider?.data as Data?)
                XCTAssertTrue(data.contains { $0 != 0 }, "Empty cell for \(character) · \(pose)")
                frames.insert(data)
                if pose == .idle(0) { XCTAssertTrue(portraits.insert(data).inserted, character.title) }
            }
            XCTAssertGreaterThan(frames.count, 1, "Static sprite for \(character)")
        }
    }

    func testEveryCharacterHasSixDistinctGroundedRestFrames() throws {
        XCTAssertEqual(PetPose.resting, [.crouch, .sit, .seatedBlink, .lie, .sleep, .lean])
        for character in PetCharacter.allCases {
            XCTAssertTrue(PetPose.supportsRest(for: character), character.title)
            var frames = Set<Data>()
            for pose in PetPose.resting {
                let label = "\(character) · \(pose)"
                let frame = try XCTUnwrap(pose.image(for: character), label)
                XCTAssertTrue(frame === pose.image(for: character), label)
                XCTAssertEqual(frame.width, 192)
                XCTAssertEqual(frame.height, 208)
                // Draw just the cell. A cropped image's data provider may still point at the entire atlas.
                let canvas = try XCTUnwrap(CGContext(data: nil, width: 192, height: 208, bitsPerComponent: 8, bytesPerRow: 192 * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                canvas.draw(frame, in: CGRect(x: 0, y: 0, width: 192, height: 208))
                let pixels = Data(bytes: try XCTUnwrap(canvas.data), count: 192 * 208 * 4)
                XCTAssertTrue(frames.insert(pixels).inserted, label)
                let bottom = (0..<208).last { y in (0..<192).contains { x in pixels[(y * 192 + x) * 4 + 3] > 127 } }
                XCTAssertEqual(try XCTUnwrap(bottom, label), Int(character.layout.feet), accuracy: 1, label)
            }
        }
    }

    func testPostureTransitionsStartFromTheVisibleFrame() {
        XCTAssertEqual(PetPosture.lie.intermediateFrames(from: .idle(4)), [.crouch, .sit, .lean])
        XCTAssertEqual(PetPosture.sleep.intermediateFrames(from: .idle(5)), [.crouch, .sit, .lean, .lie])
        XCTAssertEqual(PetPosture.sit.intermediateFrames(from: .wave(3)), [.crouch])
        XCTAssertEqual(PetPosture.lie.intermediateFrames(from: .crouch), [.sit, .lean])
        XCTAssertEqual(PetPosture.automatic.intermediateFrames(from: .sleep), [.lie, .lean, .sit, .crouch])
        XCTAssertEqual(PetPosture.automatic.intermediateFrames(from: .seatedBlink), [.crouch])
        XCTAssertEqual(PetPosture.automatic.intermediateFrames(from: .crouch), [])
        XCTAssertEqual(PetPosture.lie.intermediateFrames(from: .seatedBlink), [.lean])
        XCTAssertEqual(PetPosture.sit.intermediateFrames(from: .sleep), [.lie, .lean])
        XCTAssertEqual(PetPosture.automatic.intermediateFrames(from: .lean), [.sit, .crouch])
        XCTAssertEqual(PetPosture.sleep.intermediateFrames(from: .lean), [.lie])
        XCTAssertGreaterThan(PetPosture.sleep.pause(at: .lie), PetPosture.automatic.pause(at: .lie))
        for posture in PetPosture.allCases {
            XCTAssertTrue(posture.intermediateFrames(from: posture.pose).isEmpty)
            for other in PetPosture.allCases {
                let forward = posture.intermediateFrames(from: other.pose)
                let backward = other.intermediateFrames(from: posture.pose)
                XCTAssertEqual(forward, backward.reversed())
                XCTAssertTrue(forward.allSatisfy { posture.pause(at: $0) > 0 })
            }
        }
    }

    func testSwitchingToLegacySheetsDuringATransitionNeverRequestsAMissingFrame() {
        XCTAssertEqual(PetPosture.sleep.intermediateFrames(from: .idle(0), supportsLean: false), [.crouch, .sit, .lie])
        XCTAssertEqual(PetPosture.automatic.intermediateFrames(from: .sleep, supportsLean: false), [.lie, .sit, .crouch])
        XCTAssertEqual(PetPose.lean.available(supportsRest: true, supportsLean: false), .sit)
        for pose in PetPose.resting {
            XCTAssertEqual(pose.available(supportsRest: false, supportsLean: false), .idle(0))
            XCTAssertEqual(pose.available(supportsRest: true, supportsLean: true), pose)
        }
    }

    func testGlassesFollowTheHeadDownAndSleepIsVisibleBehindDarkLenses() throws {
        let size = PetSize.small.dimensions
        for pet in PetCharacter.allCases {
            let sitting = pet.face(for: .sit).eyes.y
            let leaning = pet.face(for: .lean).eyes.y
            let lying = pet.face(for: .lie).eyes.y
            XCTAssertLessThan(sitting, leaning, pet.title)
            XCTAssertLessThan(leaning, lying, pet.title)
            func render(_ posture: PetPosture) throws -> Data {
                let portrait = PetPortrait(character: pet, pose: .sleep, outfit: .init(sky: .sun, posture: posture))
                let image = try XCTUnwrap(ImageRenderer(content: portrait.frame(width: size.width, height: size.height)).cgImage)
                return try XCTUnwrap(image.dataProvider?.data as Data?)
            }
            // Closed eyes during a short rest and an explicitly chosen sleep use the same underlying frame.
            XCTAssertNotEqual(try render(.lie), try render(.sleep), pet.title)
        }
    }

    func testDecorationsRenderDifferentlyAtSmallestSize() throws {
        for pet in PetCharacter.allCases {
            let poses: [PetPose] = [.idle(0)] + PetPose.resting
            for pose in poses {
                var images = Set<Data>()
                for kind in [PetOutputKind.unknown, .headphones, .speaker] {
                    let size = PetSize.small.dimensions
                    let renderer = ImageRenderer(content: PetPortrait(character: pet, accessory: kind, pose: pose)
                        .frame(width: size.width, height: size.height))
                    let image = try XCTUnwrap(renderer.cgImage)
                    images.insert(try XCTUnwrap(image.dataProvider?.data as Data?))
                }
                XCTAssertEqual(images.count, 3, "\(pet) · \(pose)")
            }
        }
    }
}
