// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { homedir } from "node:os";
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

/**
 * Where ZCode keeps its data when nobody says: `~/.zcode`, or `.zcode` under
 * ZCODE_DATA_BASE_DIR when that is set, which is ZCode's own rule
 * (packages/services/src/paths.ts, `getDataBaseDir`).
 */
export function defaultDataRoot(env = process.env) {
  const base = env.ZCODE_DATA_BASE_DIR?.trim();
  return join(base || homedir(), ".zcode");
}
