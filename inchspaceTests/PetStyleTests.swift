import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import inchspace

@MainActor
final class PetStyleTests: XCTestCase {
    private func temporaryDefaults() throws -> UserDefaults {
        let suite = "PetStyleTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func waitUntil(_ check: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await check()) {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testWeatherUsesCoarseCityAndNoDeviceOrSearchDataInForecast() throws {
        let sample = #"{"results":[{"name":"测试城市","country":"示例","latitude":30.6789,"longitude":-112.3467},{"name":"第二个名称","latitude":30.6889,"longitude":-112.32},{"name":"无效城市","latitude":91,"longitude":0}]}"#
        let results = try PetWeather.parseCities(Data(sample.utf8))
        XCTAssertEqual(results.count, 1)
        let city = try XCTUnwrap(results.first)
        let request = try PetWeather.forecastRequest(city)
        XCTAssertEqual(request.host, "api.open-meteo.com")
        XCTAssertEqual(request.queryItems?.map(\.name), ["latitude", "longitude", "current"])
        XCTAssertEqual(request.queryItems?.map(\.value), ["30.7", "-112.3", "weather_code,is_day"])
        XCTAssertEqual(PetSky(code: 0, day: true), .sun)
        XCTAssertEqual(PetSky(code: 1, day: false), .none)
        XCTAssertEqual(PetSky(code: 61, day: false), .rain)
        XCTAssertEqual(PetSky(code: 95, day: true), .rain)
        XCTAssertEqual(PetSky(code: 71, day: true), .none)
    }

    func testWeatherStartsOnlyAfterCityAndSharesOneRequestUntilBothTogglesStop() async throws {
        let calls = ForecastCalls()
        let defaults = try temporaryDefaults()
        let style = PetStyleStore(defaults: defaults, forecast: { city in await calls.read(city) })
        style.start(.weatherRain)
        style.start(.weatherSun)
        await Task.yield()
        let before = await calls.cities
        XCTAssertTrue(before.isEmpty)
        let city = try XCTUnwrap(PetWeatherPlace(name: "示例", latitude: 10, longitude: 20))
        style.setPlace(city)
        try await waitUntil { style.sky == .rain }
        XCTAssertEqual(style.outfit(kinds: [.weatherRain]).sky, .rain)
        XCTAssertEqual(style.outfit(kinds: [.weatherSun]).sky, .none)
        style.stop(.weatherSun)
        style.start(.weatherSun)
        await Task.yield()
        let after = await calls.cities
        XCTAssertEqual(after, [city])
        style.stop(.weatherRain)
        XCTAssertEqual(style.sky, .rain)
        style.stop(.weatherSun)
        XCTAssertEqual(style.sky, .none)
        let restored = PetStyleStore(defaults: defaults, forecast: { _ in XCTFail("Inactive settings must not fetch weather"); return .none })
        XCTAssertEqual(restored.place, city)
        restored.setPlace(nil)
        XCTAssertNil(PetStyleStore(defaults: defaults).place)
    }

    func testWeatherRejectsLateResultAfterLocationChangeAndUsesNeutralOutfitOnFailure() async throws {
        let style = PetStyleStore(defaults: try temporaryDefaults(), forecast: { place in
            if place.name == "旧城市" {
                try? await Task.sleep(for: .milliseconds(200))
                return .sun
            }
            throw URLError(.cannotConnectToHost)
        })
        style.start(.weatherSun)
        style.setPlace(PetWeatherPlace(name: "旧城市", latitude: 10, longitude: 20))
        await Task.yield()
        style.setPlace(PetWeatherPlace(name: "新城市", latitude: 20, longitude: 30))
        try await waitUntil { style.weatherIssue != nil }
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(style.sky, .none)
        style.stop(.weatherSun)
    }

    func testHolidayCalendarPriorityAndBirthdayCanBeOmitted() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let date = try Date("2026-12-24T17:00:00Z", strategy: .iso8601)
        let birthday = PetBirthday(month: 12, day: 25)
        let both: Set<PetAlertKind> = [.christmas, .birthday]
        XCTAssertEqual(PetOutfit.holiday(on: date, kinds: both, birthday: nil, timeZone: zone), .christmas)
        XCTAssertEqual(PetOutfit.holiday(on: date, kinds: both, birthday: birthday, timeZone: zone), .birthday)
        XCTAssertNil(PetOutfit.holiday(on: date, kinds: [], birthday: birthday, timeZone: zone))
        let spring = try Date("2026-02-17T12:00:00Z", strategy: .iso8601)
        XCTAssertEqual(PetOutfit.holiday(on: spring, kinds: [.springFestival], birthday: nil, timeZone: zone), .springFestival)
        XCTAssertNil(PetOutfit.holiday(on: spring.addingTimeInterval(7 * 86400), kinds: [.springFestival], birthday: nil, timeZone: zone))
        XCTAssertTrue(PetBirthday(month: 2, day: 29).valid)
        XCTAssertFalse(PetBirthday(month: 2, day: 30).valid)
    }

    func testDailyFavoritesAndNicknameAreOptInAndSurviveRelaunch() throws {
        let defaults = try temporaryDefaults()
        let style = PetStyleStore(defaults: defaults)
        style.start(.dailyPet)
        defer { style.stop(.dailyPet) }
        style.favorites = [.nyako, .golden]
        style.nickname = "  朵朵  "
        style.personality = .lazy
        style.birthday = PetBirthday(month: 6, day: 1)
        let date = Date()
        let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: date))
        let restored = PetStyleStore(defaults: defaults)
        XCTAssertEqual(restored.daily(on: date), style.daily(on: date))
        XCTAssertTrue(style.favorites.contains(restored.daily(on: date)))
        XCTAssertNotEqual(restored.daily(on: tomorrow), style.daily(on: date))
        XCTAssertEqual(restored.displayName(for: .robot, kinds: [.nickname, .dailyPet]), "朵朵")
        XCTAssertEqual(restored.displayName(for: .robot, kinds: []), PetCharacter.robot.title)
        XCTAssertEqual(restored.outfit(kinds: [.personality]).personality, .lazy)
        XCTAssertNil(restored.outfit(kinds: []).personality)
        XCTAssertEqual(restored.birthday, style.birthday)
        XCTAssertGreaterThan(PetPersonality.quiet.tempo, PetPersonality.lively.tempo)
        XCTAssertEqual(PetPersonality.serious.preference, .reading)
        XCTAssertEqual(PetPersonality.lazy.preference, .stretch)
    }

    private func canvas(_ w: Int, _ h: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
    }

    func testCustomCharacterSaveLoadSelectAndDeleteOnlyLocalCopy() async throws {
        let directory = try scratch()
        let library = PetCustomLibrary(directory: directory.appending(path: "Library"))
        let defaults = try temporaryDefaults()
        let style = PetStyleStore(defaults: defaults, library: library)
        let context = try canvas(72, 123)
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fillEllipse(in: CGRect(x: 0, y: 0, width: 72, height: 123))
        let input = directory.appending(path: "测试角色.png")
        try writePNG(XCTUnwrap(context.makeImage()), to: input)
        try await style.add(input)
        let record = try XCTUnwrap(style.records.first)
        XCTAssertEqual(style.selected, record.id)
        XCTAssertFalse(record.animated)
        XCTAssertEqual(style.displayName(for: .robot, kinds: [.customPet]), "测试角色")
        XCTAssertEqual(style.displayName(for: .robot, kinds: []), PetCharacter.robot.title)
        let restored = PetStyleStore(defaults: defaults, library: library)
        restored.start(.customPet)
        defer { restored.stop(.customPet) }
        try await waitUntil { restored.custom != nil || restored.customIssue != nil }
        XCTAssertNil(restored.customIssue)
        XCTAssertFalse(try XCTUnwrap(restored.custom).supportsRest)
        XCTAssertEqual(try XCTUnwrap(restored.custom?.frame(9)).height, 208)
        XCTAssertNil(restored.custom?.frame(10))
        try restored.remove(record)
        XCTAssertEqual(restored.displayName(for: .robot, kinds: [.customPet]), PetCharacter.robot.title)
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.directory.path).isEmpty)
    }

    func testCustomImageRejectsInvalidBlankAndPartiallyEmptyAtlases() throws {
        let folder = try scratch()
        let url = folder.appending(path: "bad.png")
        try Data("not a png".utf8).write(to: url)
        let library = PetCustomLibrary(directory: folder)
        XCTAssertThrowsError(try library.add(url))
        let context = try canvas(960, 416)
        XCTAssertThrowsError(try PetCustomLibrary.normalize(XCTUnwrap(context.makeImage()), title: "empty"))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 208))
        XCTAssertThrowsError(try PetCustomLibrary.normalize(XCTUnwrap(context.makeImage()), title: "empty row"))
        context.fill(CGRect(x: 0, y: 208, width: 960, height: 208))
        let imported = try PetCustomLibrary.normalize(XCTUnwrap(context.makeImage()), title: "packed")
        XCTAssertTrue(imported.record.animated)
        XCTAssertFalse(imported.supportsRest)
        XCTAssertNil(imported.frame(10))
        XCTAssertTrue(try XCTUnwrap(imported.frame(9)) === imported.frame(9))
        XCTAssertEqual(imported.sheet.width, 960)
    }

    func testExtendedAtlasKeepsAllFramesInOrderAndReusesEachCropAfterRelaunch() async throws {
        try await checkAtlas(columns: 5, rows: 3)
        try await checkAtlas(columns: 4, rows: 4)
    }

    private func checkAtlas(columns: Int, rows: Int) async throws {
        let directory = try scratch()
        let library = PetCustomLibrary(directory: directory.appending(path: "Library"))
        let defaults = try temporaryDefaults()
        let style = PetStyleStore(defaults: defaults, library: library)
        let count = columns * rows
        let context = try canvas(columns * 192, rows * 208)
        for index in 0..<count {
            context.setFillColor(CGColor(gray: 1, alpha: CGFloat(index + 1) / CGFloat(count)))
            context.fill(CGRect(x: index % columns * 192 + 80, y: (rows - 1 - index / columns) * 208 + 88, width: 32, height: 32))
        }
        let input = directory.appending(path: "角色动作.png")
        try writePNG(XCTUnwrap(context.makeImage()), to: input)
        try await style.add(input)
        let imported = try XCTUnwrap(style.custom)
        let restored = PetStyleStore(defaults: defaults, library: library)
        restored.start(.customPet)
        defer { restored.stop(.customPet) }
        try await waitUntil { restored.custom != nil || restored.customIssue != nil }
        XCTAssertNil(restored.customIssue)
        for image in [imported, try XCTUnwrap(restored.custom)] {
            XCTAssertEqual(image.record, imported.record)
            XCTAssertTrue(image.record.animated)
            XCTAssertTrue(image.supportsRest)
            XCTAssertEqual(image.supportsLean, count == 16)
            XCTAssertEqual(image.sheet.width, columns * 192)
            XCTAssertEqual(image.sheet.height, rows * 208)
            XCTAssertNil(image.frame(-1))
            XCTAssertNil(image.frame(count))
            for index in 0..<count {
                let frame = try XCTUnwrap(image.frame(index))
                XCTAssertTrue(frame === image.frame(index))
                let rep = NSBitmapImageRep(cgImage: frame)
                let color = try XCTUnwrap(rep.colorAt(x: 96, y: 104))
                XCTAssertEqual(color.alphaComponent, CGFloat(index + 1) / CGFloat(count), accuracy: 0.01)
            }
        }
    }

    func testExtendedAtlasRejectsEachMissingRestFrame() throws {
        for (columns, rows) in [(5, 3), (4, 4)] {
            for index in 10..<(columns * rows) {
                let context = try canvas(columns * 192, rows * 208)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: columns * 192, height: rows * 208))
                context.clear(CGRect(x: index % columns * 192, y: (rows - 1 - index / columns) * 208, width: 192, height: 208))
                let image = try XCTUnwrap(context.makeImage())
                XCTAssertThrowsError(try PetCustomLibrary.normalize(image, title: "blank rest")) { error in
                    XCTAssertEqual(error as? PetCustomError, .blank)
                }
            }
        }
    }

    func testExtendedWebPAtlasPreservesTransparency() throws {
        let folder = try scratch()
        let input = folder.appending(path: "test.webp")
        // Single-color 960 × 624 lossless WebP, RGBA (0, 255, 0, 128). ImageIO only decodes WebP.
        let data = try XCTUnwrap(Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvv8ObEOh/AQpQwAIAAA=="))
        try data.write(to: input)
        let library = PetCustomLibrary(directory: folder.appending(path: "Library"))
        let imported = try library.add(input)
        for image in [imported, try library.load(imported.record)] {
            XCTAssertTrue(image.supportsRest)
            let frame = NSBitmapImageRep(cgImage: try XCTUnwrap(image.frame(14)))
            XCTAssertEqual(try XCTUnwrap(frame.colorAt(x: 96, y: 104)).alphaComponent, 0.5, accuracy: 0.01)
        }
    }

    func testCodexAtlasSelectsIdleAndGreetingRows() throws {
        for height in [1872, 2288] {
            let context = try canvas(1536, height)
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: height - 208, width: 192 * 6, height: 208))
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: height - 208 * 4, width: 192 * 4, height: 208))
            let imported = try PetCustomLibrary.normalize(XCTUnwrap(context.makeImage()), title: "atlas")
            XCTAssertTrue(imported.record.animated)
            XCTAssertFalse(imported.supportsRest)
            XCTAssertNil(imported.frame(10))
            let idle = NSBitmapImageRep(cgImage: try XCTUnwrap(imported.frame(5)))
            let wave = NSBitmapImageRep(cgImage: try XCTUnwrap(imported.frame(6)))
            XCTAssertGreaterThan(try XCTUnwrap(idle.colorAt(x: 10, y: 10)).redComponent, 0.9)
            XCTAssertGreaterThan(try XCTUnwrap(wave.colorAt(x: 10, y: 10)).blueComponent, 0.9)
        }
    }

    func testAutomaticAndManualPosturesYieldToInteractionsAndUnsupportedSheets() {
        let automatic = PetPosture.automatic
        XCTAssertEqual(automatic.resolved(supportsRest: true, mood: .normal, action: nil), .automatic)
        XCTAssertEqual(automatic.resolved(supportsRest: true, mood: .normal, action: .lie), .lie)
        XCTAssertEqual(automatic.resolved(supportsRest: true, mood: .normal, action: .sit), .sit)
        XCTAssertEqual(automatic.resolved(supportsRest: true, mood: .night, action: nil), .sit)
        XCTAssertEqual(automatic.resolved(supportsRest: true, mood: .idle, action: nil), .sleep)
        for posture in [PetPosture.sit, .lie, .sleep] {
            XCTAssertEqual(posture.resolved(supportsRest: true, mood: .idle, action: nil), posture == .sit ? .sit : .sleep)
            for mood: PetMood in [.normal, .night, .music, .focus] {
                XCTAssertEqual(posture.resolved(supportsRest: true, mood: mood, action: .sit), posture)
                XCTAssertEqual(posture.resolved(supportsRest: false, mood: mood, action: .lie), .automatic)
            }
            for mood: PetMood in [.playful, .heart, .working, .transfer, .approval, .alarm] {
                XCTAssertEqual(posture.resolved(supportsRest: true, mood: mood, action: nil), .automatic)
            }
        }
    }

    func testAnimatedSwaySwitchesFramesWithoutBlendingOrFading() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No window server")
        // Solid colors make ghosting measurable without depending on SwiftUI's private layer hierarchy.
        let atlas = try canvas(960, 416)
        atlas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        atlas.fill(CGRect(x: 0, y: 208, width: 960, height: 208))
        atlas.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        atlas.fill(CGRect(x: 0, y: 0, width: 960, height: 208))
        let custom = try PetCustomLibrary.normalize(XCTUnwrap(atlas.makeImage()), title: "sway")
        func portrait(raised: Bool) -> some View {
            PetPortrait(character: .maltese, pose: raised ? .wave(2) : .idle(0), mood: .music, accent: raised, custom: custom)
                .frame(width: 120, height: 112)
                .animation(.linear(duration: 0.4), value: raised)
        }
        let panel = DesktopPetPanel(defaults: try temporaryDefaults(), onTap: {}, onHide: {}, onSettings: {})
        defer { panel.close() }
        panel.alphaValue = 0.01
        panel.ignoresMouseEvents = true
        panel.update(content: portrait(raised: false), size: PetSize.medium.dimensions, toolTip: "")
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        let surface = try XCTUnwrap(panel.contentView)
        func center() throws -> NSColor {
            let pixel = try canvas(1, 1)
            pixel.translateBy(x: -surface.bounds.midX, y: -surface.bounds.midY)
            try XCTUnwrap(surface.layer?.presentation()).render(in: pixel)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(pixel.makeImage()))
            return try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertGreaterThan(try center().redComponent, 0.95)
        panel.update(content: portrait(raised: true), size: PetSize.medium.dimensions, toolTip: "")
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(20))
            let sample = try center()
            XCTAssertGreaterThan(sample.alphaComponent, 0.95)
            XCTAssertGreaterThan(abs(sample.redComponent - sample.greenComponent), 0.95)
        }
        XCTAssertGreaterThan(try center().greenComponent, 0.95)
    }

    func testActionsAndAccessoriesRenderDistinctlyAtSmallSize() throws {
        var images = Set<Data>()
        func check(_ mood: PetMood = .normal, _ outfit: PetOutfit = .init(), _ action: PetIdleAction? = nil) throws {
            let pose = outfit.posture.resolved(supportsRest: true, mood: mood, action: action).pose
            let portrait = PetPortrait(character: .lihua, pose: pose, mood: mood, accent: true, outfit: outfit, idleAction: action)
            let image = try XCTUnwrap(ImageRenderer(content: portrait.frame(width: 90, height: 84)).cgImage)
            let data = try XCTUnwrap(image.dataProvider?.data as Data?)
            XCTAssertTrue(images.insert(data).inserted, "Unexpected duplicate \(mood) \(outfit)")
        }
        for mood: PetMood in [.normal, .thinking, .working, .hot, .sweating, .transfer, .approval, .heart, .playful, .focus, .breakTime] {
            try check(mood)
        }
        for sky: PetSky in [.rain, .sun] { try check(.normal, .init(sky: sky)) }
        for holiday: PetHoliday in [.birthday, .springFestival, .christmas] { try check(.normal, .init(holiday: holiday)) }
        for action in PetIdleAction.allCases { try check(.normal, .init(), action) }
    }
}

private actor ForecastCalls {
    private(set) var cities = [PetWeatherPlace]()
    func read(_ place: PetWeatherPlace) -> PetSky { cities.append(place); return .rain }
}
