// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import SwiftUI
import ZCodeMigrateCore

/// The old Mac: show what there is, then save it as one file.
struct SaveTransferView: View {
    @EnvironmentObject private var model: TransferModel
    private var save: SaveFlow { model.save }

    var body: some View {
        VStack(spacing: 0) {
            if save.stage == .saved {
                // What happened, centred in the window: too short to scroll.
                saved.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        ScreenHeader(title: "Save a transfer file",
                                     subtitle: "Your projects, tasks and conversations on this Mac go into one file. Nothing is removed from here.")
                        if save.stage == .reading && save.summary == nil { reading }
                        if let summary = save.summary { summaryView(summary) }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            BottomBar {
                BackButton { model.go(to: .welcome) }
            } trailing: {
                if save.stage == .saved {
                    Button("Done") { model.go(to: .welcome) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Save Transfer File…") { Task { await model.saveFile() } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(save.stage != .ready)
                        .help("Saves one file that you then move to your new Mac")
                }
            }
        }
    }

    private var reading: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("Reading your projects…").font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    private func summaryView(_ summary: ExportSummary) -> some View {
        Group {
            Totals(projects: summary.projects.count, tasks: summary.totalTasks, messages: summary.messages)
            if !summary.projects.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(summary.projects.enumerated()), id: \.element.id) { index, project in
                        if index > 0 { Hairline() }
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "folder.fill").foregroundStyle(Color.accentColor).padding(.top, 2).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(project.name).font(.headline)
                                    Spacer(minLength: 8)
                                    Text(counted(project.taskCount, "task")).font(.callout).foregroundStyle(.secondary)
                                }
                                ForEach(project.folders, id: \.self) { folder in
                                    HStack(spacing: 5) {
                                        if project.missingFolders.contains(folder) {
                                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Missing on this Mac")
                                        }
                                        PathText(path: folder)
                                        if project.missingFolders.contains(folder) {
                                            Text("is missing on this Mac").font(.footnote).foregroundStyle(.orange)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 10)
                        .accessibilityElement(children: .combine)
                    }
                }
                .card()
            }
            if summary.uncategorizedTasks > 0 {
                Note(symbol: "tray", color: .secondary,
                     text: "\(counted(summary.uncategorizedTasks, "task")) that \(summary.uncategorizedTasks == 1 ? "is" : "are") not in any project \(summary.uncategorizedTasks == 1 ? "goes" : "go") in the file too.")
            }
            if summary.automations > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Include scheduled automations", isOn: Binding(
                        get: { model.save.includeAutomations },
                        set: { value in Task { await model.setIncludeAutomations(value) } }
                    ))
                    Text("They arrive switched off, so nothing runs until you turn each one on.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Note(symbol: "lock.fill", color: .secondary,
                 text: "The file holds your conversations and the places of your folders. Passwords and tokens stay on this Mac.")
            if !save.warnings.isEmpty { WarningList(warnings: save.warnings) }
        }
    }

    private var saved: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(.green).accessibilityHidden(true)
            Text("Your transfer file is saved").font(.title2.bold())
            if let file = save.savedFile {
                Text(file.lastPathComponent).font(.headline).textSelection(.enabled)
                let size = ByteCountFormatter.string(fromByteCount: Int64(save.savedBytes), countStyle: .file)
                Text("\(size) · \(counted(model.save.summary?.totalTasks ?? 0, "task")) · \(counted(model.save.summary?.projects.count ?? 0, "project"))")
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button("Show in Finder") { model.showSavedFileInFinder() }
                    ShareLink(item: file) {
                        Label("Share…", systemImage: "square.and.arrow.up")
                    }
                }
                .padding(.top, 4)
            }
            Text("Move it to your new Mac with AirDrop, a USB stick or a shared disk. There, open it with ZCode Transfer.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
    }
}
