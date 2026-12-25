// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// Draws every screen of the app to images, light and dark, so that the app's looks can be
// reviewed without clicking through it.
//
//   Snapshots <world folder> <output folder>
//
// The world folder is the pair of "Macs" the JavaScript suite seeds and keeps with KEEP=1
// (Scripts/snapshots.sh takes care of that). Nothing is written to anyone's real ZCode data:
// the new Mac is a copy made in the output folder, and the old Mac's data is only read.

import AppKit
import SwiftUI
import ZCodeMigrateCore
import ZCodeTransferUI

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: Snapshots <world folder> <output folder>\n".utf8))
    exit(2)
}
let world = URL(fileURLWithPath: (arguments[1] as NSString).standardizingPath)
let output = URL(fileURLWithPath: (arguments[2] as NSString).standardizingPath)

// ---- A desktop that answers from a script -----------------------------------------------------

@MainActor
final class ScriptedDesktop: Platform {
    var dataRoot: String
    var saveLocation: URL?
    var transferFile: URL?
    var folderAnswers: [URL] = []
    var running = false

    init(dataRoot: String) { self.dataRoot = dataRoot }

    func chooseSaveLocation(suggestedName: String) async -> URL? { saveLocation }
    func chooseTransferFile() async -> URL? { transferFile }
    func chooseFolder(message: String) async -> URL? { folderAnswers.isEmpty ? nil : folderAnswers.removeFirst() }
    func revealInFinder(_ url: URL) {}
    func isZCodeRunning() -> Bool { running }
    func quitZCode() async -> Bool {
        running = false
        return true
    }
    @discardableResult func openZCode() -> Bool { true }
    func runningMarkers() -> [String] { [] }
}

// ---- Driving the model and drawing -----------------------------------------------------------

@MainActor func pause(_ seconds: TimeInterval = 0.15) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}

var names: [String] = []
/// Kept until the end: a window that goes away while its view is still being drawn takes the
/// process with it.
var windows: [NSWindow] = []

/// Draws the window as it stands, in both appearances, and one image with the two side by side.
@MainActor func shoot(_ model: TransferModel, _ name: String) throws {
    names.append(name)
    var panels: [CGImage] = []
    for dark in [false, true] {
        // A window of the app paints the system background behind SwiftUI's content. An off-screen
        // one does not, so it is painted here, or every screen would come out transparent.
        let content = ZStack(alignment: .top) {
            Rectangle().fill(Color(nsColor: .windowBackgroundColor))
            RootView().environmentObject(model)
        }
        let hosting = NSHostingView(rootView: content)
        let fitting = hosting.fittingSize
        hosting.frame = CGRect(x: 0, y: 0, width: RootView.width, height: max(RootView.minHeight, ceil(fitting.height)))
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        pause(0.05)
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { throw NSError(domain: "snapshots", code: 1) }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("\(name)\(dark ? "-dark" : "-light").png"))
        panels.append(rep.cgImage!)
        windows.append(window)
    }

    // Light on the left, dark on the right, with a gutter between them.
    let gutter = 24
    let first = panels[0], second = panels[1]
    let width = first.width + second.width + gutter
    let height = max(first.height, second.height)
    let sheet = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    sheet.setFillColor(CGColor(red: 0.42, green: 0.42, blue: 0.44, alpha: 1))
    sheet.fill(CGRect(x: 0, y: 0, width: width, height: height))
    sheet.draw(first, in: CGRect(x: 0, y: 0, width: first.width, height: first.height))
    sheet.draw(second, in: CGRect(x: first.width + gutter, y: 0, width: second.width, height: second.height))
    let side = sheet.makeImage()!
    try NSBitmapImageRep(cgImage: side).representation(using: .png, properties: [:])!
        .write(to: output.appendingPathComponent("\(name).png"))
}

// SwiftUI and AppKit expect an application to exist, even one that never shows a window.
let application = NSApplication.shared
application.setActivationPolicy(.prohibited)

try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
let sandbox = output.appendingPathComponent("sandbox", isDirectory: true)
try? FileManager.default.removeItem(at: sandbox)
try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)

// The old Mac, with two of its folders back, as it was when the export was made.
let oldHome = world.appendingPathComponent("old-mac/.zcode").path
let oldUser = (oldHome as NSString).deletingLastPathComponent
func makeFolder(_ name: String, remote: String?) throws {
    let folder = join(oldUser, name)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    if let remote {
        try FileManager.default.createDirectory(atPath: join(folder, ".git"), withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = \(remote)\n".write(toFile: join(folder, ".git", "config"), atomically: true, encoding: .utf8)
    }
}
try makeFolder("alpha", remote: "git@example.com:anna/alpha.git")
try makeFolder("beta", remote: nil)

// The new Mac is a copy, so that bringing over here changes nothing the tests rely on.
let newMac = sandbox.appendingPathComponent("new-mac", isDirectory: true)
try FileManager.default.copyItem(at: world.appendingPathComponent("new-mac"), to: newMac)
let newHome = newMac.appendingPathComponent(".zcode").path

// The transfer file, as the app's own save screen would have made it.
let transferFile = sandbox.appendingPathComponent("ZCode Transfer 2026-12-24.zcodetransfer")
try TransferFile.write(directory: world.appendingPathComponent("export"), to: transferFile)

// ---- Saving on the old Mac -------------------------------------------------------------------

let oldDesktop = ScriptedDesktop(dataRoot: oldHome)
let saving = TransferModel(platform: oldDesktop)
try shoot(saving, "01-welcome")
await saving.startSaving()
try shoot(saving, "02-save-ready")
saving.activity = "Reading your projects…"
try shoot(saving, "03-save-working")
saving.activity = nil
oldDesktop.saveLocation = sandbox.appendingPathComponent("Desktop/ZCode Transfer 2026-12-24.zcodetransfer")
await saving.saveFile()
try shoot(saving, "04-save-saved")

let unsetup = TransferModel(platform: ScriptedDesktop(dataRoot: join(sandbox.path, "nowhere", ".zcode")))
await unsetup.startSaving()
try shoot(unsetup, "05-save-no-zcode")

// From here on, the old Mac is another computer: its folders are nowhere on this one, except
// where the new Mac has a copy of its own.
for name in ["alpha", "beta"] { try FileManager.default.removeItem(atPath: join(oldUser, name)) }

// ---- Bringing over on the new Mac ------------------------------------------------------------

let desktop = ScriptedDesktop(dataRoot: newHome)
desktop.transferFile = transferFile
let model = TransferModel(platform: desktop)
await model.startBringingOver()
try shoot(model, "06-bring-choosing")

await model.openTransferFile(transferFile)
try shoot(model, "07-bring-review")

await model.skip(model.bringOver.projects[1].folders[0])
try shoot(model, "08-bring-review-skipped")
await model.unskip(model.bringOver.projects[1].folders[0])

desktop.folderAnswers = [newMac]
await model.lookForFolders()
try shoot(model, "09-bring-review-looked")
let beta2 = newMac.appendingPathComponent("beta2", isDirectory: true)
try FileManager.default.createDirectory(at: beta2, withIntermediateDirectories: true)
desktop.folderAnswers = [beta2]
await model.chooseFolder(for: model.bringOver.projects[1].folders[0])
try shoot(model, "10-bring-review-found")

model.activity = "Bringing over the conversations…"
try shoot(model, "11-bring-working")
model.activity = nil

desktop.running = true
await model.refreshBackups()
await model.bringOver()
try shoot(model, "12-bring-done")
let backup = model.bringOver.importBackup

await model.startAnotherFile()
try shoot(model, "13-bring-choosing-after")

desktop.running = true
await model.undo(backup!)
try shoot(model, "14-bring-undone")

// A file that is not one, and a file with nothing new in it.
let other = TransferModel(platform: desktop)
let broken = sandbox.appendingPathComponent("broken.zcodetransfer")
try Data("not a transfer file".utf8).write(to: broken)
await other.openTransferFile(broken)
try shoot(other, "15-bring-problem")

await other.startAnotherFile()
await other.openTransferFile(transferFile)
await other.skipAllMissing()
await other.bringOver()
await other.startAnotherFile()
await other.openTransferFile(transferFile)
try shoot(other, "16-bring-nothing-to-do")

try? FileManager.default.removeItem(at: sandbox)
print("Rendered \(names.count) screens, light and dark, to \(output.path)")
