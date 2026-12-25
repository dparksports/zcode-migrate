// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import AppKit
import UniformTypeIdentifiers
import ZCodeMigrateCore

/// The real desktop: save and open panels, Finder, and ZCode itself.
@MainActor
public final class MacPlatform: Platform {
    public static let zcodeBundleIdentifier = "dev.zcode.app"
    private static let transferType = UTType(filenameExtension: TransferFile.fileExtension) ?? .zip
    private static let dataRootKey = "zcodeDataRoot"

    public init() {}

    private func onMain<T>(_ body: @escaping @MainActor () -> T) async -> T {
        await MainActor.run { body() }
    }

    /// `~/.zcode`, unless the person pointed somewhere else because they moved it in ZCode's settings.
    public var dataRoot: String {
        if let chosen = UserDefaults.standard.string(forKey: Self.dataRootKey), isDirectory(chosen) { return chosen }
        return join(NSHomeDirectory(), ".zcode")
    }

    public func setDataRoot(_ path: String?) {
        if let path { UserDefaults.standard.set(path, forKey: Self.dataRootKey) } else { UserDefaults.standard.removeObject(forKey: Self.dataRootKey) }
    }

    public func chooseSaveLocation(suggestedName: String) async -> URL? {
        await onMain {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            panel.allowedContentTypes = [Self.transferType]
            panel.allowsOtherFileTypes = true
            panel.canCreateDirectories = true
            panel.prompt = "Save"
            panel.message = "One file with your projects, their tasks and conversations. It has no passwords in it."
            panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            return panel.runModal() == .OK ? panel.url : nil
        }
    }

    public func chooseTransferFile() async -> URL? {
        await onMain {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowedContentTypes = [Self.transferType, .folder]
            panel.allowsMultipleSelection = false
            panel.prompt = "Open"
            panel.message = "The file you saved with ZCode Transfer on your old Mac."
            panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            return panel.runModal() == .OK ? panel.url : nil
        }
    }

    public func chooseFolder(message: String) async -> URL? {
        await onMain {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Choose"
            panel.message = message
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            return panel.runModal() == .OK ? panel.url : nil
        }
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private var runningZCode: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.zcodeBundleIdentifier)
    }

    public func isZCodeRunning() -> Bool { !runningZCode.isEmpty }

    public func quitZCode() async -> Bool {
        for application in runningZCode { application.terminate() }
        // A graceful quit: ZCode is given up to fifteen seconds to put its data in order.
        for _ in 0..<75 where !runningZCode.isEmpty {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return runningZCode.isEmpty
    }

    @discardableResult
    public func openZCode() -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.zcodeBundleIdentifier) else { return false }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        return true
    }
}
