import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 4 || args.count == 5 else {
    fail("Usage: swift Support/Scripts/pack-pet.swift Nyako spritesheet.webp Nyako.png [NyakoRest.png]")
}
let character = args[1].lowercased()
let input = URL(fileURLWithPath: args[2])
let output = URL(fileURLWithPath: args[3])
guard input.standardizedFileURL != output.standardizedFileURL, output.pathExtension.lowercased() == "png" else {
    fail("Choose a separate .png output file.")
}

let width = 192, height = 208
let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let atlas = CGImageSourceCreateImageAtIndex(source, 0, options)
else { fail("Cannot open \(input.path)") }
let sourceColumns: Int
switch (atlas.width, atlas.height) {
case (1536, 1872), (1536, 2288): sourceColumns = 8
case (960, 416), (960, 624): sourceColumns = 5
case (768, 832): sourceColumns = 4
default: fail("Expected a Codex or InchSpace sheet at \(input.path)")
}

var restStrip: CGImage?
if args.count == 5 {
    let rest = URL(fileURLWithPath: args[4])
    guard rest.standardizedFileURL != output.standardizedFileURL,
          let source = CGImageSourceCreateWithURL(rest as CFURL, nil),
          let strip = CGImageSourceCreateImageAtIndex(source, 0, options),
          [5 * width, 6 * width].contains(strip.width), strip.height == height
    else { fail("Expected a separate 960×208 or 1152×208 rest strip at \(rest.path)") }
    restStrip = strip
}
let count = 10 + (restStrip?.width ?? 0) / width
let columns = count == 16 ? 4 : 5
let rows = count / columns
guard let canvas = CGContext(data: nil, width: columns * width, height: rows * height, bitsPerComponent: 8,
                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
else { fail("Could not allocate the sprite sheet.") }

// Keep the first ten frame indices stable when changing the number of columns.
let greetingRow = character == "jiajia" ? 4 : 3
for index in 0..<count {
    let frame: CGImage?
    if index >= 10 {
        frame = restStrip?.cropping(to: CGRect(x: (index - 10) * width, y: 0, width: width, height: height))
    } else {
        let sourceIndex = sourceColumns == 8 && index >= 6 ? greetingRow * 8 + index - 6 : index
        frame = atlas.cropping(to: CGRect(x: sourceIndex % sourceColumns * width, y: sourceIndex / sourceColumns * height,
                                          width: width, height: height))
    }
    guard let frame else { fail("Cannot crop frame \(index).") }
    canvas.draw(frame, in: CGRect(x: index % columns * width, y: (rows - 1 - index / columns) * height, width: width, height: height))
}

guard let sheet = canvas.makeImage(),
      let png = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)
else { fail("Cannot create \(output.path)") }
let notice = "Modified by InchSpace. Reachy Mini frames from mattt/pollen-codex-pets, adapted and repacked for desktop animation. Copyright 2025 Pollen Robotics. Apache-2.0. See DesktopPetLicenses.txt."
let metadata = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: notice]] as CFDictionary
CGImageDestinationAddImage(png, sheet, character == "reachy" ? metadata : nil)
guard CGImageDestinationFinalize(png) else { fail("Cannot write \(output.path)") }
