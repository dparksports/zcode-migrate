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

/** A path the way Windows writes it: a drive letter, or a network share (`\\server\share`). */
export function isWindowsPath(path) {
  return /^(?:[A-Za-z]:|\\\\)/.test(path);
}

/**
 * Longest-prefix path mapper. A mapping matches only on a segment boundary, so
 * `/a/b` never rewrites `/a/bc`. Mappings are applied once: a target that itself
 * starts with another source is not rewritten again.
 *
 * Windows paths (`C:\Users\…`, `\\server\share\…`) are matched the way Windows
 * treats them: either slash is a separator, and letter case does not matter. What
 * comes after the mapping keeps its own letter case and takes the slash of the
 * folder it is mapped to, so that the result is the string ZCode itself writes on
 * the target, whatever system the export came from. ZCode hashes this string as it
 * is, so two spellings of one folder would be two workspaces to it.
 */
export function createPathMapper(entries) {
  const sorted = [...entries]
    .filter((entry) => entry.from)
    .map((entry) => ({ from: stripTrailingSeparators(entry.from), to: stripTrailingSeparators(entry.to), reason: entry.reason ?? null }))
    .map((entry) => ({
      ...entry,
      windows: isWindowsPath(entry.from),
      key: isWindowsPath(entry.from) ? entry.from.replace(/\\/g, "/").toLowerCase() : entry.from,
      // The slash the target is written with, wherever the export came from: backslash when the
      // folder it is mapped to is written Windows-style.
      separator: isWindowsPath(entry.to) && !entry.to.includes("/") ? "\\" : "/",
    }))
    .sort((a, b) => b.from.length - a.from.length);

  /** The part of `path` after `entry.from`, with `/` for every slash, or null when the entry does not apply. */
  function restAfter(path, entry) {
    if (isWindowsPath(path) !== entry.windows) return null;
    const slashed = entry.windows ? path.replace(/\\/g, "/") : path;
    const key = entry.windows ? slashed.toLowerCase() : slashed;
    if (key === entry.key) return "";
    if (!key.startsWith(`${entry.key}/`)) return null;
    // The rest keeps the letter case it was stored with. Folding case can change a string's
    // length, for a few characters; only then is the folded rest used.
    return slashed.length === key.length ? slashed.slice(entry.key.length) : key.slice(entry.key.length);
  }

  function map(path) {
    if (typeof path !== "string" || path === "") return path;
    for (const entry of sorted) {
      const rest = restAfter(path, entry);
      if (rest === null) continue;
      return entry.to + (entry.separator === "\\" ? rest.replace(/\//g, "\\") : rest);
    }
    return path;
  }

  /** The mapping that applies to `path`, with the reason it was given, or null when the path is left unchanged. */
  map.ruleFor = (path) => {
    if (typeof path !== "string" || path === "") return null;
    return sorted.find((entry) => restAfter(path, entry) !== null) ?? null;
  };

  return map;
}

function stripTrailingSeparators(path) {
  return path.length > 1 ? path.replace(/[\\/]+$/, "") : path;
}
