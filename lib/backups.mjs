// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { copyFile, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { sha256 } from "./archive.mjs";
import { UserError } from "./errors.mjs";
import { locateStores } from "./stores.mjs";

/**
 * Undo, for the apps: every import takes a backup first (`import.mjs`), and this
 * lists those backups and puts one back. The same two functions exist in the
 * Swift engine (`restoreBackup`, `listBackups`); a backup one of them took, the
 * other puts back.
 */

/** Every import backup under a data root, newest first, undone ones included. */
export async function listBackups(dataRoot) {
  const root = join(dataRoot, "import-backups");
  const backups = [];
  for (const name of await readdir(root).catch(() => [])) {
    const dir = join(root, name);
    const document = await readRecord(dir);
    if (!document) continue;
    backups.push({
      id: dir,
      dir,
      createdAt: new Date(document.createdAt).getTime(),
      exportCreatedAt: document.export?.createdAt ? new Date(document.export.createdAt).getTime() : null,
      exportPath: document.export?.path ?? "",
      // When this backup was put back, which undid the import it was taken for.
      restoredAt: document.restoredAt ? new Date(document.restoredAt).getTime() : null,
    });
  }
  return backups.sort((a, b) => b.createdAt - a.createdAt);
}

/**
 * Puts both databases back exactly as they were before an import, and records
 * that it did, so that nothing offers to undo the same import twice. ZCode must
 * be quit.
 */
export async function restoreBackup(dataRoot, backup) {
  const document = await readRecord(backup.dir);
  if (!document?.files) throw new UserError(`The backup ${backup.dir} has no readable backup.json.`);
  const stores = locateStores(dataRoot);
  const targets = [
    ["tasks-index.sqlite", stores.tasksIndex],
    ["db.sqlite", stores.cliDb],
  ];
  // Verify every file before touching anything.
  const verified = [];
  for (const [name, target] of targets) {
    const source = join(backup.dir, name);
    const expected = document.files[name];
    const bytes = await readFile(source).catch(() => null);
    if (!expected || !bytes || expected.sha256 !== sha256(bytes)) {
      throw new UserError(`The backup file ${name} is missing or does not match its recorded hash.`, { detail: "Nothing was changed." });
    }
    verified.push([source, target]);
  }
  for (const [source, target] of verified) {
    for (const sidecar of ["-wal", "-shm"]) await rm(`${target}${sidecar}`, { force: true });
    await rm(target, { force: true });
    await copyFile(source, target);
  }
  // The databases are back by now, so a backup that cannot be marked is not a failed restore.
  await writeFile(join(backup.dir, "backup.json"), `${JSON.stringify({ ...document, restoredAt: new Date().toISOString() }, null, 2)}\n`).catch(
    () => {},
  );
}

async function readRecord(dir) {
  const document = await readFile(join(dir, "backup.json"), "utf8")
    .then(JSON.parse)
    .catch(() => null);
  return document?.format === "zcode-import-backup" ? document : null;
}
