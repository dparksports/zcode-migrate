// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import SwiftUI
import ZCodeMigrateCore

// Shared pieces of the window. Everything uses the system fonts, colours and controls, so the
// app follows the person's appearance (light or dark), accent colour and text size settings.

public struct RootView: View {
    /// The window is this wide, and as tall as what it shows between `minHeight` and `maxHeight`.
    /// Beyond the maximum, the screen scrolls.
    public static let width: CGFloat = 640
    public static let minHeight: CGFloat = 580
    public static let maxHeight: CGFloat = 720

    @EnvironmentObject private var model: TransferModel
    public init() {}

    public var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if model.problem != nil { ProblemBanner() }
                switch model.screen {
                case .welcome: WelcomeView()
                case .save: SaveTransferView()
                case .bringOver: BringOverView()
                }
            }
            if let activity = model.activity { WorkingOverlay(text: activity) }
        }
        .frame(width: Self.width)
        .frame(minHeight: Self.minHeight, maxHeight: Self.maxHeight)
    }
}

// ---- Pieces ----------------------------------------------------------------------------------

/// A problem, in the window where the person is looking, with what to do about it.
struct ProblemBanner: View {
    @EnvironmentObject private var model: TransferModel

    var body: some View {
        if let problem = model.problem {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Problem")
                VStack(alignment: .leading, spacing: 2) {
                    Text(problem.title).font(.headline)
                    Text(problem.text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button { model.problem = nil } label: {
                    Image(systemName: "xmark").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.4)))
            .padding(.horizontal, 24)
            .padding(.top, 16)
        }
    }
}

/// Covers the window while work is going on, and says what.
struct WorkingOverlay: View {
    let text: String

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 28)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// The row of buttons along the bottom of the window: the way back on the left, the way forward on the right.
struct BottomBar<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                leading()
                Spacer(minLength: 0)
                trailing()
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(.bar)
        }
    }
}

struct ScreenHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold())
            Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The app's mark: the same picture as its icon in the Dock.
struct Emblem: View {
    var size: CGFloat = 76

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.30, green: 0.36, blue: 0.96), Color(red: 0.62, green: 0.34, blue: 0.94)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: size * 0.40, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension View {
    /// A quiet group of related things.
    func card() -> some View {
        padding(.horizontal, 14)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Rows with a hairline between them.
struct Rows<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .card()
    }
}

struct Hairline: View {
    var body: some View {
        Divider().overlay(Color.primary.opacity(0.25)).padding(.leading, 30)
    }
}

/// A small caption that qualifies a name, like "adds to your existing project".
struct Tag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.08), in: Capsule())
    }
}

struct Stat: View {
    let number: Int
    let label: String

    var body: some View {
        VStack(spacing: 1) {
            Text("\(number)").font(.system(.title, design: .rounded).bold()).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(number) \(label)")
    }
}

struct Totals: View {
    let projects: Int
    let tasks: Int
    let messages: Int?

    var body: some View {
        HStack(spacing: 0) {
            Stat(number: projects, label: "Projects")
            Divider().frame(height: 28)
            Stat(number: tasks, label: "Tasks")
            if let messages {
                Divider().frame(height: 28)
                Stat(number: messages, label: "Messages")
            }
        }
        .card()
        .padding(.vertical, 4)
    }
}

/// A sentence with an icon: a note worth reading before going on.
struct Note: View {
    let symbol: String
    let color: Color
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct WarningList: View {
    let warnings: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    Text(warning).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Warnings: " + warnings.joined(separator: " "))
    }
}

struct BackButton: View {
    let action: () -> Void

    var body: some View {
        Button("Back", action: action)
            .keyboardShortcut(.cancelAction)
    }
}

/// A file or folder path, abbreviated with the home folder as `~`, kept to one line.
struct PathText: View {
    let path: String
    var prominent = false

    var body: some View {
        Text(displayPath(path))
            .font(.footnote)
            .foregroundStyle(prominent ? Color.primary : Color.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}
