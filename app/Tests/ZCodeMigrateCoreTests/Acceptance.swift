// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Testing
@testable import ZCodeMigrateCore

// The scenarios share one world and rebuild its "new Mac" as they go, so they must not
// overlap: the outer suite is serialized, and each area is one nested suite.
@Suite("Acceptance scenarios", .serialized)
struct Acceptance {
    @Suite("Export", .serialized) struct ExportScenarios {}
    @Suite("Import", .serialized) struct ImportScenarios {}
    @Suite("Command line", .serialized) struct CommandLineScenarios {}
    @Suite("One transfer file", .serialized) struct TransferFileScenarios {}
}
