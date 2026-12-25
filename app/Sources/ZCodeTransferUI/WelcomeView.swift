// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import SwiftUI

/// The first screen: what this does, in three steps, and which Mac this is.
struct WelcomeView: View {
    @EnvironmentObject private var model: TransferModel

    var body: some View {
        // The group of what this is and what to do, in the middle; the promise about passwords last.
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 26) {
                Emblem()
                VStack(spacing: 6) {
                    Text("Move ZCode to another Mac").font(.title2.bold())
                    Text("Takes your projects, their tasks and conversations from one Mac to another.")
                        .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                HStack(alignment: .top, spacing: 14) {
                    Step(number: 1, title: "Save on your old Mac", text: "One file holds the projects, tasks and conversations on that Mac.")
                    Step(number: 2, title: "Move the file", text: "AirDrop it, or use a USB stick or a shared disk.")
                    Step(number: 3, title: "Open it on your new Mac", text: "ZCode Transfer puts everything in place.")
                }
                .padding(.horizontal, 6)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Which Mac is this?").font(.headline)
                    HStack(alignment: .top, spacing: 12) {
                        ChoiceButton(symbol: "square.and.arrow.up", title: "Save a transfer file", text: "This is my old Mac.") {
                            Task { await model.startSaving() }
                        }
                        ChoiceButton(symbol: "square.and.arrow.down", title: "Bring over from a file", text: "This is my new Mac.") {
                            Task { await model.startBringingOver() }
                        }
                    }
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 32)
            Spacer(minLength: 0)
            Note(symbol: "lock.fill", color: .secondary, text: "Passwords and tokens never leave a Mac.")
                .padding(.horizontal, 32)
        }
        .padding(.vertical, 28)
    }
}

private struct Step: View {
    let number: Int
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(number)")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.accentColor))
                .accessibilityLabel("Step \(number)")
            Text(title).font(.headline)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// One of the two ways to start: a button as wide as the space it shares with the other, with
/// a line under it that says which Mac it is for.
private struct ChoiceButton: View {
    let symbol: String
    let title: String
    let text: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 5) {
            Button(action: action) {
                Label(title, systemImage: symbol)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }
}
