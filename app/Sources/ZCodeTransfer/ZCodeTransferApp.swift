// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import AppKit
import SwiftUI
import ZCodeTransferUI

@main
struct ZCodeTransferApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model: TransferModel

    @MainActor
    init() {
        let model = TransferModel(platform: MacPlatform())
        _model = StateObject(wrappedValue: model)
        // The work folder holds a copy of what is saved while it is being saved. It must not
        // outlive the app, not even when an earlier run could not end cleanly.
        TransferModel.removeAbandonedWorkFolders()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { model.discardWorkFolder() }
        }
    }

    var body: some Scene {
        // One window: the app walks one person through one thing at a time.
        Window("ZCode Transfer", id: "main") {
            RootView()
                .environmentObject(model)
                .onOpenURL { url in
                    // A transfer file double-clicked in Finder, or dropped on the Dock icon.
                    Task { await model.openTransferFile(url) }
                }
        }
        .windowResizability(.contentSize)
        .commands {
            // There is nothing to "new" here, so the menu offers the two things a person can start.
            CommandGroup(replacing: .newItem) {
                Button("Save a Transfer File…") { Task { await model.startSaving() } }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Bring Over from a Transfer File…") { Task { await model.chooseTransferFile() } }
                    .keyboardShortcut("o")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// A utility app: with its one window closed, it is not running any more.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, shouldHandleReopen sender: Any, hasVisibleWindows flag: Bool) -> Bool {
        // Clicking the Dock icon brings the window back instead of doing nothing.
        if !flag { application.windows.first { $0.canBecomeKey }?.makeKeyAndOrderFront(nil) }
        return true
    }
}
