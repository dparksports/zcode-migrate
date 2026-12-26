// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import SwiftUI
import ZCodeMigrateCore

/// The new Mac: open a transfer file, see what will happen and where, then let it happen.
struct BringOverView: View {
    @EnvironmentObject private var model: TransferModel
    @ViewState private var confirmingQuit = false
    @ViewState private var confirmingUndo: ImportBackup?
    private var flow: BringOverFlow { model.bringOver }

    private var taskCount: Int { flow.projects.reduce(0) { $0 + $1.taskCount } + flow.looseTaskCount }

    /// What happened, centred in the window: too short to scroll, and better looking in the middle.
    private var isResult: Bool { flow.stage == .done || (flow.stage == .reviewing && flow.nothingToDo) }

    var body: some View {
        VStack(spacing: 0) {
            if isResult {
                Group { if flow.nothingToDo { review } else { done } }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch flow.stage {
                        case .choosing: choosing
                        case .reviewing: review
                        case .done: done
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            bar
        }
        .confirmationDialog("Quit ZCode to bring everything over?", isPresented: $confirmingQuit, titleVisibility: .visible) {
            Button("Quit ZCode and Continue") { Task { await model.bringOver() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("ZCode has to be closed while its data changes. It opens again by itself afterwards.")
        }
        .alert("Undo this import?", isPresented: Binding(get: { confirmingUndo != nil }, set: { if !$0 { confirmingUndo = nil } }),
               presenting: confirmingUndo) { backup in
            Button("Cancel", role: .cancel) {}
            Button("Undo It", role: .destructive) { Task { await model.undo(backup) } }
        } message: { backup in
            Text("ZCode goes back to how it was right before the import at \(backup.createdAt.formatted(date: .abbreviated, time: .shortened)). "
                 + "Anything you did in ZCode since then is lost as well. ZCode closes for a moment and opens again.")
        }
    }

    // ---- Choosing a file ----------------------------------------------------------------------

    private var choosing: some View {
        Group {
            ScreenHeader(title: "Bring over from a transfer file",
                         subtitle: "Your projects, tasks and conversations appear in ZCode on this Mac.")
            DropZone { url in Task { await model.openTransferFile(url) } }
            HStack(spacing: 12) {
                Button("Choose Transfer File…") { Task { await model.chooseTransferFile() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                Text("or double-click the file in Finder.").foregroundStyle(.secondary)
            }
            if model.withoutFolder.taskCount > 0 { withoutFolderCard }
            if let note = flow.undoNote {
                Note(symbol: "checkmark.circle.fill", color: .green, text: note)
            }
            if !flow.backups.isEmpty { earlierImports }
        }
    }

    /// Tasks already on this Mac whose folder is not here: what that means, and the way out.
    private var withoutFolderCard: some View {
        let counts = model.withoutFolder
        let one = counts.taskCount == 1
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(counted(counts.taskCount, "task")) on this Mac \(one ? "is" : "are") without \(one ? "its folder" : "their folders")")
                        .font(.headline)
                    Text("ZCode cannot run commands in \(one ? "it" : "them") until \(one ? "its folder is" : "their folders are") here. No file from the old Mac is needed: a file of what is on this Mac is saved and opened, and \(one ? "its folder" : "their folders") found or chosen.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button(one ? "Point It at Its Folder…" : "Point Them at Their Folders…") { Task { await model.repairFolders() } }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.orange.opacity(0.3)))
    }

    private var earlierImports: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Brought over earlier").font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(flow.backups.prefix(3).enumerated()), id: \.element.id) { index, backup in
                    if index > 0 { Hairline() }
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(backup.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                            Text(backup.exportPath.isEmpty ? "From a transfer file" : (backup.exportPath as NSString).lastPathComponent)
                                .font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Button { confirmingUndo = backup } label: { Text("Undo…").foregroundStyle(.red) }
                            .help("Puts ZCode back as it was before this import")
                    }
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                }
            }
            .card()
        }
    }

    // ---- Review -------------------------------------------------------------------------------

    private var review: some View {
        Group {
            ScreenHeader(title: flow.nothingToDo ? "Everything in this file is already here" : "Bring these over?",
                         subtitle: reviewSubtitle)
            if flow.nothingToDo {
                // Nothing will be written, so where the folders are does not matter.
                Note(symbol: "checkmark.circle.fill", color: .green,
                     text: "ZCode on this Mac already has every task in this file, so there is nothing to change.")
                if flow.noFolderHere > 0 {
                    Note(symbol: "exclamationmark.triangle.fill", color: .orange, text: withoutFolder(flow.noFolderHere, howToMend: true))
                }
            } else {
                if !flow.missing.isEmpty { missingBanner }
            }
            if !flow.nothingToDo && !flow.projects.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(flow.projects.enumerated()), id: \.element.id) { index, project in
                        if index > 0 { Hairline() }
                        ProjectRow(project: project)
                    }
                }
                .card()
            }
            if !flow.nothingToDo && flow.looseTaskCount > 0 { looseTasks }
            if !flow.nothingToDo { notes }
            if !flow.warnings.isEmpty { WarningList(warnings: flow.warnings) }
        }
    }

    private var reviewSubtitle: String {
        var parts = [counted(flow.projects.count, "project"), counted(taskCount, "task")]
        if let savedAt = flow.savedAt { parts.insert("Saved \(savedAt.formatted(date: .abbreviated, time: .shortened))", at: 0) }
        if let version = flow.sourceVersion { parts.append("ZCode \(version)") }
        return parts.joined(separator: " · ")
    }

    private var missingBanner: some View {
        let missing = flow.missing
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(counted(missing.count, "folder")) from the old Mac \(missing.count == 1 ? "has" : "have") not been found here yet")
                        .font(.headline)
                    Text("ZCode needs a project’s folder to exist: without it, the project gets no new task and its tasks cannot run commands. Point at the folder that holds your work on this Mac, and ZCode Transfer matches the rest by git remote or by name.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let note = flow.searchNote { Text(note).font(.callout) }
                }
            }
            HStack(spacing: 12) {
                Button("Look for My Projects…") { Task { await model.lookForFolders() } }
                Button("Continue Without Them") { Task { await model.skipAllMissing() } }
                    .help("Brings the tasks over with the folder paths they had on the old Mac. Those projects get no new task, and their tasks cannot run commands, until their folders are here.")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.orange.opacity(0.3)))
    }

    private var looseTasks: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "tray").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("\(counted(flow.looseTaskCount, "task")) not in any project").font(.headline)
            }
            if flow.looseFolders.isEmpty {
                Text("They keep the folders they had on the old Mac.").font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(flow.looseFolders.enumerated()), id: \.element.id) { index, folder in
                        if index > 0 { Hairline() }
                        FolderLine(folder: folder).padding(.vertical, 8)
                    }
                }
                .card()
            }
        }
    }

    @ViewBuilder private var notes: some View {
        if flow.alreadyHere > 0 {
            Note(symbol: "checkmark.circle", color: .green,
                 text: "\(counted(flow.alreadyHere, "task")) already on this Mac \(flow.alreadyHere == 1 ? "is" : "are") left alone.")
        }
        if flow.pointedNow > 0 {
            Note(symbol: "checkmark.circle", color: .green,
                 text: "\(counted(flow.pointedNow, "task")) already on this Mac \(flow.pointedNow == 1 ? "is" : "are") pointed at \(flow.pointedNow == 1 ? "its folder" : "their folders"), found now.")
        }
        if flow.deletedHere > 0 {
            Note(symbol: "trash", color: .secondary,
                 text: "\(counted(flow.deletedHere, "task")) \(flow.deletedHere == 1 ? "was" : "were") deleted for good on this Mac and won’t come back.")
        }
        if flow.automations > 0 {
            Note(symbol: "clock.badge.checkmark", color: .secondary,
                 text: "\(counted(flow.automations, "scheduled automation")) arrive\(flow.automations == 1 ? "s" : "") switched off.")
        }
        if flow.noFolderHere > 0 {
            Note(symbol: "exclamationmark.triangle.fill", color: .orange, text: withoutFolder(flow.noFolderHere, howToMend: true))
        }
    }

    // ---- Done ---------------------------------------------------------------------------------

    private var done: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(.green).accessibilityHidden(true)
                .padding(.top, 4)
            if flow.nothingToDo {
                Text("Everything is already on this Mac").font(.title2.bold())
                Text("ZCode already has every task in this file.").foregroundStyle(.secondary)
            } else {
                Text(doneTitle(flow)).font(.title2.bold()).multilineTextAlignment(.center)
                if flow.resultPointed > 0, flow.resultTasks + flow.resultProjects > 0 {
                    Note(symbol: "checkmark.circle", color: .green,
                         text: "\(counted(flow.resultPointed, "task")) already on this Mac \(flow.resultPointed == 1 ? "is" : "are") pointed at \(flow.resultPointed == 1 ? "its folder" : "their folders").")
                }
                if flow.reopened {
                    Note(symbol: "arrow.clockwise", color: .secondary, text: "ZCode is opening again. Your projects are in its sidebar.")
                } else {
                    Note(symbol: "sidebar.left", color: .secondary, text: "Open ZCode to find your projects in its sidebar.")
                    Button("Open ZCode") { model.platform.openZCode() }
                }
            }
            if flow.noFolderHere > 0 {
                Note(symbol: "exclamationmark.triangle.fill", color: .orange, text: withoutFolder(flow.noFolderHere, howToMend: true))
            }
            if let backup = flow.importBackup {
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive.badge.timemachine").foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("A copy of ZCode’s data from just before is kept in:").font(.callout)
                        // The folder that holds it, which is short enough to read whole.
                        PathText(path: (backup.dir as NSString).deletingLastPathComponent, prominent: true)
                    }
                    Spacer(minLength: 8)
                    Button("Show in Finder") { model.platform.revealInFinder(URL(fileURLWithPath: backup.dir)) }
                        .controlSize(.small)
                }
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // ---- The buttons along the bottom ---------------------------------------------------------

    @ViewBuilder private var bar: some View {
        switch flow.stage {
        case .choosing:
            BottomBar { BackButton { model.go(to: .welcome) } } trailing: { EmptyView() }
        case .reviewing:
            BottomBar {
                BackButton { Task { await model.startAnotherFile() } }
            } trailing: {
                if flow.nothingToDo {
                    Button("Done") { Task { await model.startAnotherFile() } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Bring Over") {
                        if model.zcodeRunning { confirmingQuit = true } else { Task { await model.bringOver() } }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.missing.isEmpty)
                    .help(flow.missing.isEmpty ? "" : "Find the missing folders first, or continue without them")
                }
            }
        case .done:
            BottomBar {
                Button("Bring Over Another File") { Task { await model.startAnotherFile() } }
            } trailing: {
                if flow.importBackup != nil {
                    Button { confirmingUndo = flow.importBackup } label: { Text("Undo This Import…").foregroundStyle(.red) }
                }
                Button("Done") { Task { await model.startAnotherFile(); model.go(to: .welcome) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// ---- Words -----------------------------------------------------------------------------------

/// What it means that a project is here without its main folder, and how that is mended.
private func withoutFolder(_ count: Int, howToMend: Bool) -> String {
    let one = count == 1
    let said = "\(counted(count, "project")) \(one ? "is" : "are") here without \(one ? "its folder" : "their folders"): ZCode starts no new task in \(one ? "it" : "them"), and \(one ? "its tasks" : "their tasks") cannot run commands, until \(one ? "the folder is" : "they are") on this Mac."
    return howToMend ? "\(said) Once \(one ? "its folder is" : "their folders are") here, point \(one ? "it" : "them") at \(one ? "the folder" : "the folders") from here, with a file or without one: nothing is brought over twice." : said
}

/// What the done screen is about: what came over, or what was pointed at its folder when nothing did.
private func doneTitle(_ flow: BringOverFlow) -> String {
    if flow.resultTasks + flow.resultProjects == 0, flow.resultPointed > 0 {
        return flow.resultPointed == 1 ? "Pointed 1 task at its folder" : "Pointed \(counted(flow.resultPointed, "task")) at their folders"
    }
    return "Brought over \(counted(flow.resultProjects, "project")) and \(counted(flow.resultTasks, "task"))"
}

// ---- Rows ------------------------------------------------------------------------------------

/// Accepts a transfer file dragged onto it from Finder.
struct DropZone: View {
    let open: (URL) -> Void
    @ViewState private var targeted = false

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.and.arrow.down").font(.system(size: 30, weight: .medium)).foregroundStyle(Color.accentColor)
            Text("Drag a transfer file here").font(.headline)
            Text("It ends in .\(TransferFile.fileExtension)").font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 150)
        .background(Color.accentColor.opacity(targeted ? 0.14 : 0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(targeted ? 1 : 0.5), style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: [6]))
        )
        .dropDestination(for: URL.self) { items, _ in
            guard let url = items.first else { return false }
            open(url)
            return true
        } isTargeted: { targeted = $0 }
        .animation(.easeOut(duration: 0.15), value: targeted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Transfer file")
        .accessibilityHint("Drag a transfer file here, or use the button below to choose one")
    }
}

private struct ProjectRow: View {
    let project: ProjectReview
    @EnvironmentObject private var model: TransferModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "folder.fill").foregroundStyle(Color.accentColor).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(project.name).font(.headline)
                    if let existing = project.joinsExisting { Tag(text: "added to your “\(existing)”") }
                    if let name = project.arrivesAs { Tag(text: "arrives as “\(name)”") }
                    if project.pointed { Tag(text: "already here; pointed at its folder") }
                    Spacer(minLength: 8)
                    Text(counted(project.taskCount, "task")).font(.callout).foregroundStyle(.secondary)
                }
                ForEach(project.folders) { folder in
                    FolderLine(folder: folder)
                }
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }
}

/// One folder: whether it is here, where, and what can be done about it when it is not.
private struct FolderLine: View {
    let folder: FolderReview
    @EnvironmentObject private var model: TransferModel

    private var mark: (symbol: String, color: Color, label: String) {
        if folder.found { return ("checkmark.circle.fill", .green, "Found") }
        if folder.skipped { return ("minus.circle", .secondary, "Continuing without this folder") }
        return ("exclamationmark.triangle.fill", .orange, "Not found")
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: mark.symbol).foregroundStyle(mark.color).accessibilityLabel(mark.label)
            VStack(alignment: .leading, spacing: 1) {
                if folder.found {
                    if folder.mapped != folder.original {
                        PathText(path: folder.mapped, prominent: true)
                        if let how = folder.how { Text("was \(displayPath(folder.original)) · \(how)").font(.caption).foregroundStyle(.secondary) }
                    } else {
                        PathText(path: folder.mapped)
                        if let how = folder.how { Text(how).font(.caption).foregroundStyle(.secondary) }
                    }
                } else if folder.skipped {
                    PathText(path: folder.original)
                    Text(folder.primary ? "is not on this Mac: ZCode starts no new task in the project, and its tasks cannot run commands, until its folder is here" : "is not on this Mac; tasks keep the path they had")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    PathText(path: folder.original, prominent: true)
                    Text(folder.taskTitle.map { "for the task “\($0)”: not on this Mac yet" } ?? "is not on this Mac yet")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 8)
            if folder.skipped {
                Button("Look Again") { Task { await model.unskip(folder) } }.controlSize(.small)
            } else if !folder.found {
                Button("Choose Folder…") { Task { await model.chooseFolder(for: folder) } }.controlSize(.small)
                Button("Continue Without") { Task { await model.skip(folder) } }.controlSize(.small)
            }
        }
        .buttonStyle(.bordered)
    }
}
