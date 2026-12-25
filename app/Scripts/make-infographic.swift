// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// Draws the README's pictures with the system toolkit, the way the app itself is drawn: the
// system font, the system label colours, generous margins, and a light and a dark variant of
// each, so the README follows the reader's appearance like the app follows its window's.
//
//   swift app/Scripts/make-infographic.swift <preview folder> <output folder>
//
// The preview folder is what Scripts/snapshots.sh rendered (app/preview). The output folder gets:
//   zcode-transfer-light.png, zcode-transfer-dark.png   the icon, the three steps, three screens
//   how-it-works-light.png,    how-it-works-dark.png    the old Mac, the transfer file, the new Mac

import AppKit

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: make-infographic.swift <preview folder> <output folder>\n".utf8))
    exit(2)
}
let preview = URL(fileURLWithPath: (CommandLine.arguments[1] as NSString).standardizingPath)
let output = URL(fileURLWithPath: (CommandLine.arguments[2] as NSString).standardizingPath)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let scale: CGFloat = 2
var canvasSize = NSSize.zero

// The system colours, by appearance: label and secondary label for text, the system accent, and
// the quiet greys of a window chrome. Backgrounds are the ones Apple's own pages use.
struct Palette {
    let background: NSColor
    let label: NSColor
    let secondary: NSColor
    let accent: NSColor
    let bar: NSColor
    let windowBackground: NSColor
    let hairline: NSColor
    let shadow: CGColor
}

let light = Palette(
    background: NSColor(calibratedRed: 0.958, green: 0.961, blue: 0.969, alpha: 1),
    label: NSColor(calibratedWhite: 0.11, alpha: 1),
    secondary: NSColor(calibratedWhite: 0.44, alpha: 1),
    accent: NSColor(calibratedRed: 0, green: 0.48, blue: 1, alpha: 1),
    bar: NSColor(calibratedWhite: 0.925, alpha: 1),
    windowBackground: .white,
    hairline: NSColor.black.withAlphaComponent(0.14),
    shadow: NSColor.black.withAlphaComponent(0.22).cgColor
)

let dark = Palette(
    background: NSColor(calibratedRed: 0.112, green: 0.112, blue: 0.122, alpha: 1),
    label: NSColor(calibratedWhite: 0.96, alpha: 1),
    secondary: NSColor(calibratedWhite: 0.64, alpha: 1),
    accent: NSColor(calibratedRed: 0.04, green: 0.52, blue: 1, alpha: 1),
    bar: NSColor(calibratedWhite: 0.17, alpha: 1),
    windowBackground: NSColor(calibratedWhite: 0.14, alpha: 1),
    hairline: NSColor.white.withAlphaComponent(0.18),
    shadow: NSColor.black.withAlphaComponent(0.6).cgColor
)

let trafficLights: [NSColor] = [
    NSColor(calibratedRed: 1.00, green: 0.373, blue: 0.341, alpha: 1),
    NSColor(calibratedRed: 0.996, green: 0.737, blue: 0.180, alpha: 1),
    NSColor(calibratedRed: 0.157, green: 0.784, blue: 0.251, alpha: 1),
]

// ---- Drawing ---------------------------------------------------------------------------------

/// Makes a canvas of `scale`× resolution, sized in points, and hands the body the drawing.
func draw(_ width: CGFloat, _ height: CGFloat, to name: String, _ body: () throws -> Void) throws {
    canvasSize = NSSize(width: width, height: height)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0) ?? {
        FileHandle.standardError.write(Data("cannot make a canvas\n".utf8)); exit(1)
    }()
    rep.size = canvasSize
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    try body()
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
    print("wrote \(name) (\(Int(width * scale)) × \(Int(height * scale)))")
}

/// The bottom edge of a box whose top edge is `top` points below the top of the canvas.
func bottom(_ top: CGFloat, _ height: CGFloat) -> CGFloat { canvasSize.height - top - height }

func roundedRect(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

/// Draws text in a box given from the top left; returns the height it used.
@discardableResult
func text(_ string: String, font: NSFont, _ color: NSColor, x: CGFloat, top: CGFloat,
          width: CGFloat = 10_000, alignment: NSTextAlignment = .left) -> CGFloat {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    let attributed = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
    let measured = attributed.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).size
    let height = ceil(measured.height)
    attributed.draw(in: NSRect(x: x, y: bottom(top, height), width: width, height: height))
    return height
}

/// An SF Symbol, tinted, drawn centred in the box at its own aspect, or stretched to fill it
/// (for an arrow that spans the gap between two cards).
func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, _ color: NSColor,
            in frame: NSRect, stretched: Bool = false) {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
          let image = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
              .applying(NSImage.SymbolConfiguration(paletteColors: [color]))) else { return }
    if stretched {
        image.draw(in: frame)
        return
    }
    let natural = image.size
    let scale = min(frame.width / natural.width, frame.height / natural.height)
    let size = NSSize(width: natural.width * scale, height: natural.height * scale)
    image.draw(in: NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height))
}

/// The app's mark: the same picture as its icon.
func icon(_ size: CGFloat, x: CGFloat, top: CGFloat) {
    let frame = NSRect(x: x, y: bottom(top, size), width: size, height: size)
    let shape = roundedRect(frame, size * 0.23)
    NSGradient(starting: NSColor(calibratedRed: 0.30, green: 0.36, blue: 0.96, alpha: 1),
               ending: NSColor(calibratedRed: 0.62, green: 0.34, blue: 0.94, alpha: 1))?
        .draw(in: shape, angle: -45)
    symbol("arrow.left.arrow.right", pointSize: size * 0.40, weight: .bold, .white,
           in: frame.insetBy(dx: size * 0.19, dy: size * 0.19))
}

/// A rendered screen in a Mac window: a title bar with traffic lights, content cropped below.
func windowMock(_ screen: NSImage, in frame: NSRect, palette: Palette) {
    let radius: CGFloat = 10
    let barHeight: CGFloat = 26
    let shape = roundedRect(frame, radius)
    let context = NSGraphicsContext.current!.cgContext
    context.saveGState()
    context.setShadow(offset: NSSize(width: 0, height: -9), blur: 30, color: palette.shadow)
    palette.windowBackground.setFill()
    shape.fill()
    context.restoreGState()

    // The screen's own render, cropped by the window.
    NSGraphicsContext.current!.saveGraphicsState()
    shape.addClip()
    let height = frame.width * screen.size.height / screen.size.width
    screen.draw(in: NSRect(x: frame.minX, y: frame.maxY - barHeight - height, width: frame.width, height: height))
    NSGraphicsContext.current!.restoreGraphicsState()

    // The title bar, clipped to the rounded top, with a hairline under it.
    NSGraphicsContext.current!.saveGraphicsState()
    shape.addClip()
    palette.bar.setFill()
    NSBezierPath(rect: NSRect(x: frame.minX, y: frame.maxY - barHeight, width: frame.width, height: barHeight)).fill()
    palette.hairline.setFill()
    NSBezierPath(rect: NSRect(x: frame.minX, y: frame.maxY - barHeight, width: frame.width, height: 1)).fill()
    NSGraphicsContext.current!.restoreGraphicsState()

    let dot: CGFloat = 9
    for (index, color) in trafficLights.enumerated() {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: frame.minX + 12 + CGFloat(index) * 16, y: frame.maxY - barHeight / 2 - dot / 2,
                                    width: dot, height: dot)).fill()
    }

    palette.hairline.setStroke()
    shape.lineWidth = 1
    shape.stroke()
}

/// One of the three steps, as the welcome screen has them: a numbered circle, a title, a caption.
func step(_ number: Int, _ title: String, _ caption: String, x: CGFloat, top: CGFloat, width: CGFloat, palette: Palette) {
    let circle: CGFloat = 26
    palette.accent.setFill()
    NSBezierPath(ovalIn: NSRect(x: x, y: bottom(top, circle), width: circle, height: circle)).fill()
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    NSAttributedString(string: "\(number)", attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold),
                                                        .foregroundColor: NSColor.white, .paragraphStyle: paragraph])
        .draw(in: NSRect(x: x, y: bottom(top, circle) - 1, width: circle, height: circle))
    let titleTop = top + circle + 10
    let used = text(title, font: .systemFont(ofSize: 14, weight: .semibold), palette.label, x: x, top: titleTop, width: width)
    _ = text(caption, font: .systemFont(ofSize: 12), palette.secondary, x: x, top: titleTop + used + 4, width: width)
}

/// A Mac as a card: its symbol, a name, and what happens there.
func mac(_ title: String, _ caption: String, x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat, palette: Palette) {
    let frame = NSRect(x: x, y: bottom(top, height), width: width, height: height)
    let shape = roundedRect(frame, 14)
    palette.windowBackground.setFill()
    shape.fill()
    palette.hairline.setStroke()
    shape.lineWidth = 1
    shape.stroke()
    symbol("laptopcomputer", pointSize: 44, palette.label, in: NSRect(x: frame.minX, y: frame.maxY - 84, width: frame.width, height: 56))
    let used = text(title, font: .systemFont(ofSize: 16, weight: .semibold), palette.label, x: frame.minX, top: top + 94, width: frame.width, alignment: .center)
    _ = text(caption, font: .systemFont(ofSize: 12), palette.secondary, x: frame.minX + 14, top: top + 94 + used + 6, width: frame.width - 28, alignment: .center)
}

/// The transfer file as a card with a dashed edge, like something being handed over.
func transferDocument(_ name: String, x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat, palette: Palette) {
    let frame = NSRect(x: x, y: bottom(top, height), width: width, height: height)
    let shape = roundedRect(frame, 14)
    palette.accent.setStroke()
    shape.setLineDash([6, 5], count: 2, phase: 0)
    shape.lineWidth = 1.5
    shape.stroke()
    symbol("doc.richtext", pointSize: 38, palette.accent, in: NSRect(x: frame.minX, y: frame.maxY - 72, width: frame.width, height: 48))
    _ = text(name, font: .systemFont(ofSize: 11.5), palette.secondary, x: frame.minX + 12, top: top + 86, width: frame.width - 24, alignment: .center)
}

/// An arrow between two cards, with what carries the file above it.
func arrow(between left: CGFloat, _ right: CGFloat, top: CGFloat, caption: String, palette: Palette) {
    let span = right - left
    _ = text(caption, font: .systemFont(ofSize: 10.5), palette.secondary, x: left, top: top, width: span, alignment: .center)
    symbol("arrow.right", pointSize: 22, weight: .medium, palette.accent, in: NSRect(x: left, y: bottom(top + 40, 26), width: span, height: 26), stretched: true)
}

// ---- The two pictures ------------------------------------------------------------------------

let steps: [(String, String)] = [
    ("Save on your old Mac", "One file holds the projects, tasks and conversations on that Mac."),
    ("Move the file", "AirDrop it, or use a USB stick or a shared disk."),
    ("Open it on your new Mac", "ZCode Transfer puts everything in place."),
]

func loadScreen(_ name: String) -> NSImage {
    guard let image = NSImage(contentsOf: preview.appendingPathComponent(name)) else {
        FileHandle.standardError.write(Data("cannot read \(name) in \(preview.path); run Scripts/snapshots.sh first\n".utf8))
        exit(1)
    }
    return image
}

func hero(_ mode: String, _ palette: Palette) throws {
    try draw(1000, 620, to: "zcode-transfer\(mode).png") {
        palette.background.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: canvasSize)).fill()

        icon(60, x: 44, top: 40)
        text("ZCode Transfer", font: .systemFont(ofSize: 28, weight: .bold), palette.label, x: 120, top: 42)
        text("Move ZCode to another Mac", font: .systemFont(ofSize: 15), palette.secondary, x: 120, top: 82)

        let slot: CGFloat = (1000 - 88 - 48) / 3
        for (index, spec) in steps.enumerated() {
            step(index + 1, spec.0, spec.1, x: 44 + CGFloat(index) * (slot + 24), top: 152, width: slot - 10, palette: palette)
        }

        // The single-appearance renders: the light picture shows the app in light, the dark one in dark.
        let screens = ["01-welcome\(mode).png", "02-save-ready\(mode).png", "07-bring-review\(mode).png"]
        for (index, name) in screens.enumerated() {
            let screen = loadScreen(name)
            // Every window hangs from the same line; a short screen makes a short window.
            let content = slot * screen.size.height / screen.size.width
            let height = min(296, 26 + ceil(content))
            windowMock(screen, in: NSRect(x: 44 + CGFloat(index) * (slot + 24), y: bottom(284, height), width: slot, height: height), palette: palette)
        }
    }
}

func flow(_ mode: String, _ palette: Palette) throws {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    let fileName = "ZCode Transfer \(formatter.string(from: Date())).zcodetransfer"
    try draw(1080, 360, to: "how-it-works\(mode).png") {
        palette.background.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: canvasSize)).fill()
        mac("Old Mac", "Save a transfer file", x: 50, top: 88, width: 240, height: 184, palette: palette)
        transferDocument(fileName, x: 420, top: 96, width: 240, height: 168, palette: palette)
        mac("New Mac", "Open it — everything lands in ZCode", x: 790, top: 88, width: 240, height: 184, palette: palette)
        arrow(between: 290, 420, top: 150, caption: "AirDrop, a USB stick\nor a shared disk", palette: palette)
        arrow(between: 660, 790, top: 150, caption: "double-click it, or drag\nit onto the app", palette: palette)
    }
}

for (mode, palette) in [("-light", light), ("-dark", dark)] {
    try hero(mode, palette)
    try flow(mode, palette)
}
