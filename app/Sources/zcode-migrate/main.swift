// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation
import ZCodeMigrateCore

// Output goes straight to the file descriptors: exit(_:) does not flush buffered streams,
// so a pipe to another program would lose whatever was still waiting.
let code = CommandLineTool.main(
    CommandLine.arguments.dropFirst().map { $0 },
    out: { try? FileHandle.standardOutput.write(contentsOf: Data($0.utf8)) },
    err: { try? FileHandle.standardError.write(contentsOf: Data($0.utf8)) }
)
exit(code)
