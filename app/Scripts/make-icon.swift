// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// Draws the app icon and writes it as an .icns.
//
//   swift Scripts/make-icon.swift <output.icns>
//
// The picture is the one the welcome screen draws in code (the "emblem"): a rounded square in
// the two blues of the app, with two arrows that say "from here to there". It is drawn again at
// every size rather than scaled down, so the small sizes stay crisp.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift Scripts/make-icon.swift <output.icns>\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: arguments[1])

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
    CGColor(red: red, green: green, blue: blue, alpha: 1)
}

/// The icon at `pixels` × `pixels`.
func render(_ pixels: Int) -> CGImage? {
    guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let size = CGFloat(pixels)
    context.setShouldAntialias(true)
    context.interpolationQuality = .high

    // Apple's icon grid: the shape sits inside the canvas with a margin, a little less of it when small.
    let margin = size * (pixels <= 32 ? 0.06 : 0.10)
    let side = size - margin * 2
    let radius = side * 0.235
    let shape = CGPath(roundedRect: CGRect(x: margin, y: margin, width: side, height: side), cornerWidth: radius, cornerHeight: radius, transform: nil)

    // The body: indigo into violet, light at the top left.
    context.saveGState()
    context.addPath(shape)
    context.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [
        color(0.31, 0.40, 0.98), color(0.36, 0.33, 0.93), color(0.66, 0.36, 0.95),
    ] as CFArray, locations: [0, 0.55, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: margin, y: size - margin), end: CGPoint(x: size - margin, y: margin), options: [])
    // A soft light across the top half, as if the surface were glass.
    if let shine = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.22), CGColor(red: 1, green: 1, blue: 1, alpha: 0),
    ] as CFArray, locations: [0, 1]) {
        context.drawLinearGradient(shine, start: CGPoint(x: 0, y: size), end: CGPoint(x: 0, y: size * 0.45), options: [])
    }
    context.restoreGState()

    // Two arrows: one leaving on the right, one arriving on the left.
    let unit = side / 824          // the drawing below is laid out on an 824-point square
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: margin + x * unit, y: margin + (824 - y) * unit) }
    context.setStrokeColor(color(1, 1, 1))
    context.setFillColor(color(1, 1, 1))
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setLineWidth(62 * unit)

    // The upper arrow points right.
    context.move(to: point(190, 318)); context.addLine(to: point(560, 318)); context.strokePath()
    context.move(to: point(520, 228)); context.addLine(to: point(636, 318)); context.addLine(to: point(520, 408))
    context.closePath(); context.strokePath()
    // The lower arrow points left.
    context.move(to: point(634, 506)); context.addLine(to: point(264, 506)); context.strokePath()
    context.move(to: point(304, 416)); context.addLine(to: point(188, 506)); context.addLine(to: point(304, 596))
    context.closePath(); context.strokePath()

    return context.makeImage()
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw NSError(domain: "zcode-icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not write \(url.path)"])
    }
}

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-icon-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }
let iconset = folder.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

// What iconutil expects: each point size, and its double for Retina screens.
var failed = false
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        if let image = render(points * scale) {
            try writePNG(image, to: iconset.appendingPathComponent(name))
        } else {
            FileHandle.standardError.write(Data("Could not draw the icon at \(points * scale) pixels\n".utf8))
            failed = true
        }
    }
}
guard !failed else { exit(1) }

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed with status \(process.terminationStatus)\n".utf8))
    exit(1)
}
try? FileManager.default.removeItem(at: output.deletingPathExtension().appendingPathExtension("iconset"))
print("Icon written to \(output.path)")
