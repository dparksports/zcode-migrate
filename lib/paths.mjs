// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { createHash } from "node:crypto";

// Re-implementations of the path-derived identifiers ZCode computes. Each one
// names its source of truth in the ZCode repo; keep them byte-for-byte
// equivalent, because the desktop index and the CLI session store are joined on
// these values.

/** `resolveWorkspaceKey` — packages/shared/src/task-realtime-core.ts */
export function workspaceKey(workspacePath, workspaceIdentity) {
  return workspaceIdentity?.trim() || workspacePath;
}

/** `getWorkspaceHash` — packages/services/src/paths.ts (sha256 prefix, 12 hex). */
export function workspaceHash(workspacePath, workspaceIdentity) {
  return createHash("sha256")
    .update(workspaceKey(workspacePath, workspaceIdentity))
    .digest("hex")
    .slice(0, 12);
}

/** `slugify` + `projectIdFromDirectory` — apps/zcode-cli/packages/core/src/runtime/helpers/project.ts */
export function projectIdFromDirectory(directory) {
  const slug =
    directory
      .toLowerCase()
      .replace(/[^a-z0-9._-]+/g, "-")
      .replace(/^-+|-+$/g, "") || "session";
  return `proj_${slug.slice(0, 80) || "default"}`;
}

/**
 * Longest-prefix path mapper. A mapping matches only on a segment boundary, so
 * `/a/b` never rewrites `/a/bc`. Mappings are applied once: a target that itself
 * starts with another source is not rewritten again.
 */
export function createPathMapper(entries) {
  const sorted = [...entries]
    .filter((entry) => entry.from)
    .map((entry) => ({ from: stripTrailingSlash(entry.from), to: stripTrailingSlash(entry.to) }))
    .sort((a, b) => b.from.length - a.from.length);

  function map(path) {
    if (typeof path !== "string" || path === "") return path;
    for (const entry of sorted) {
      if (path === entry.from || path.startsWith(`${entry.from}/`)) {
        return entry.to + path.slice(entry.from.length);
      }
    }
    return path;
  }

  /** The mapping that applies to `path`, or null when the path is left unchanged. */
  map.ruleFor = (path) =>
    sorted.find((entry) => path === entry.from || path.startsWith(`${entry.from}/`)) ?? null;

  return map;
}

function stripTrailingSlash(path) {
  return path.length > 1 ? path.replace(/\/+$/, "") : path;
}
