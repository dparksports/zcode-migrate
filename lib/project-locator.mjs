// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { execFile } from "node:child_process";
import { readdir, stat } from "node:fs/promises";
import { basename, join } from "node:path";
import { promisify } from "node:util";
import { UserError } from "./errors.mjs";

const execFileAsync = promisify(execFile);

/** Folders that hold dependencies or build output, never somebody's project. */
const SKIPPED = new Set([
  "node_modules",
  "Pods",
  "DerivedData",
  "Library",
  "__pycache__",
  "site-packages",
  "venv",
  "Applications",
  "Pictures",
  "Music",
  "Movies",
  // Where Windows keeps what macOS keeps in the hidden Library folder.
  "AppData",
]);
const FOLDER_LIMIT = 50_000;
const TIME_LIMIT_MS = 8_000;

/**
 * Finds where an old computer's project folders are on this one, so that nobody
 * has to type a path. The same search as the Swift engine's `ProjectLocator`;
 * keep the two finding the same folders.
 *
 * The person points at a folder that holds their work (their home folder, say, or
 * "Projects"). Every repository below it is read, and each exported folder is
 * matched to one of them: first by git remote, which is precise, and then by
 * folder name, which is only accepted when exactly one folder of that name is in
 * range. Anything ambiguous is left for the person to choose.
 *
 * Returns `{ matches, foldersSearched }`, where `matches` maps each exported
 * folder's old path to `{ folder, how }`, `how` being "same git remote" or
 * "same folder name".
 */
export async function locateProjects(wanted, { root, maxDepth = 5 }) {
  if (!(await isDirectory(root))) throw new UserError(`${root} is not a folder.`);
  const start = Date.now();
  const reposByRemote = new Map();
  const foldersByName = new Map();
  const remoteOf = new Map();
  // One `git` call per folder at most, for the matching below and for the tie-break on names.
  const originOf = new Map();
  const gitOrigin = async (directory) => {
    if (!originOf.has(directory)) {
      originOf.set(
        directory,
        execFileAsync("git", ["-C", directory, "remote", "get-url", "origin"], { timeout: 3000 })
          .then(({ stdout }) => stdout.trim() || null)
          .catch(() => null),
      );
    }
    return originOf.get(directory);
  };
  let searched = 0;
  let frontier = [join(root)];
  for (let depth = 0; depth <= Math.max(0, maxDepth); depth += 1) {
    const next = [];
    for (const directory of frontier) {
      searched += 1;
      if (searched > FOLDER_LIMIT || Date.now() - start > TIME_LIMIT_MS) break;
      const remote = await gitOrigin(directory);
      if (remote) {
        push(reposByRemote, remote, directory);
        remoteOf.set(directory, remote);
      }
      push(foldersByName, basename(directory), directory);
      for (const name of await readdir(directory).catch(() => [])) {
        // Hidden folders hold git's own data, caches and editor settings, not projects.
        if (name.startsWith(".") || SKIPPED.has(name)) continue;
        const child = join(directory, name);
        if (await isDirectory(child)) next.push(child);
      }
    }
    frontier = next;
    if (frontier.length === 0 || Date.now() - start > TIME_LIMIT_MS) break;
  }

  const matches = new Map();
  const taken = new Set();
  const unique = [...new Map(wanted.map((folder) => [folder.path, folder])).values()].sort((a, b) => (a.path < b.path ? -1 : 1));
  const unmatched = () => unique.filter((folder) => !matches.has(folder.path));

  for (const folder of unmatched()) {
    if (!folder.remote) continue;
    const candidates = (reposByRemote.get(folder.remote) ?? []).filter((candidate) => !taken.has(candidate));
    if (candidates.length === 1) {
      matches.set(folder.path, { folder: candidates[0], how: "same git remote" });
      taken.add(candidates[0]);
    }
  }
  const byName = new Map();
  for (const folder of unique) push(byName, basename(folder.path), folder);
  for (const folder of unmatched()) {
    const name = basename(folder.path);
    // A name that two exported folders share cannot tell them apart.
    if (byName.get(name)?.length !== 1) continue;
    const candidates = (foldersByName.get(name) ?? []).filter((candidate) => !taken.has(candidate));
    // Several folders of that name: one repository among plain folders is still a good answer.
    const repositories = candidates.filter((candidate) => remoteOf.has(candidate));
    const pick = candidates.length === 1 ? candidates[0] : repositories.length === 1 ? repositories[0] : null;
    if (pick) {
      matches.set(folder.path, { folder: pick, how: "same folder name" });
      taken.add(pick);
    }
  }
  return { matches, foldersSearched: searched };
}

function push(map, key, value) {
  if (!map.has(key)) map.set(key, []);
  map.get(key).push(value);
}

async function isDirectory(path) {
  return stat(path).then(
    (info) => info.isDirectory(),
    () => false,
  );
}
