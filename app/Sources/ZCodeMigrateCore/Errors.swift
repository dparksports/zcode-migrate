// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

/// A failure the user can act on: shown as is, without a stack trace.
public struct UserError: Error, LocalizedError, Sendable {
    public let message: String
    public let detail: String?

    public init(_ message: String, detail: String? = nil) {
        self.message = message
        self.detail = detail
    }

    public var errorDescription: String? { message }
    public var recoverySuggestion: String? { detail }

    /// The message and the detail on separate lines, as the command line prints them.
    public var plainText: String { detail.map { "\(message)\n\($0)" } ?? message }
}
