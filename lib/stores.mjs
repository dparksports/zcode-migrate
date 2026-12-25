// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { join } from "node:path";

/**
 * Layout of a ZCode data root. Both databases keep these relative paths when
 * the data directory is relocated from within the app.
 */
export function locateStores(dataRoot) {
  return {
    dataRoot,
    tasksIndex: join(dataRoot, "v2", "tasks-index.sqlite"),
    cliDb: join(dataRoot, "cli", "db", "db.sqlite"),
    sessionsDir: join(dataRoot, "v2", "sessions"),
  };
}
