// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { createHash } from "node:crypto";
import { copyFile, mkdir, readFile, readdir, stat, writeFile } from "node:fs/promises";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { UserError } from "./errors.mjs";
import { openTransferFile } from "./transfer-file.mjs";

export const FORMAT = "zcode-export";
export const FORMAT_VERSION = 1;

/** Same rule ZCode applies to a session id before it is used in a file path. */
export const TASK_ID_PATTERN = /^[A-Za-z0-9_-]+$/;

/** Files an archive may legitimately gain in transit (Finder, zip tooling). */
const TRANSIT_NOISE = new Set([".DS_Store", "__MACOSX"]);

export function sha256(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

/** Rows go into JSON verbatim; anything that is not a SQLite primitive must fail loudly, not corrupt. */
export function assertJsonSafe(value, where) {
  if (value === null || typeof value === "string" || typeof value === "number" || typeof value === "boolean") {
    return value;
  }
  if (Array.isArray(value)) {
    for (const item of value) assertJsonSafe(item, where);
    return value;
  }
  if (typeof value === "object" && Object.getPrototypeOf(value) === Object.prototype) {
    for (const [key, item] of Object.entries(value)) assertJsonSafe(item, `${where}.${key}`);
    return value;
  }
  throw new UserError(`Unsupported value type ${typeof value} in ${where}`, {
    detail: "SQLite returned a value that is not text, integer or real (a BLOB or an oversized integer).",
  });
}

export class ArchiveWriter {
  constructor(root) {
    this.root = root;
    this.files = {};
  }

  async writeJson(relPath, value, { compact = false } = {}) {
    const text = compact ? JSON.stringify(value) : `${JSON.stringify(value, null, 2)}\n`;
    return this.writeBytes(relPath, Buffer.from(text, "utf8"));
  }

  async writeBytes(relPath, bytes) {
    await mkdir(dirname(join(this.root, relPath)), { recursive: true });
    await writeFile(join(this.root, relPath), bytes);
    this.files[relPath] = { sha256: sha256(bytes), bytes: bytes.length };
    return this.files[relPath];
  }

  async copy(relPath, sourcePath) {
    await mkdir(dirname(join(this.root, relPath)), { recursive: true });
    const target = join(this.root, relPath);
    await copyFile(sourcePath, target);
    const bytes = await readFile(target);
    this.files[relPath] = { sha256: sha256(bytes), bytes: bytes.length };
    return this.files[relPath];
  }

  async finish(manifestFields) {
    const manifest = {
      format: FORMAT,
      formatVersion: FORMAT_VERSION,
      ...manifestFields,
      files: { ...this.files, ...(manifestFields.files ?? {}) },
    };
    await writeFile(join(this.root, "manifest.json"), `${JSON.stringify(manifest, null, 2)}\n`);
    return manifest;
  }
}

function assertSafeRelative(relPath) {
  const normalized = relPath.split(sep).join("/");
  if (
    isAbsolute(relPath) ||
    normalized.startsWith("/") ||
    normalized.includes("\\") ||
    normalized.split("/").some((segment) => segment === "" || segment === ".." || segment === ".")
  ) {
    throw new UserError(`Unsafe file path in export manifest: ${relPath}`);
  }
}

/**
 * Opens an export and verifies it before anything is read from it: format,
 * version, and the size + sha256 of every file listed in the manifest. The export
 * is a folder, or one transfer file made from it (`lib/transfer-file.mjs`).
 * `name` is how to name the file in what goes wrong, when that is not its path.
 */
export async function openArchive(target, name = target) {
  const root = resolve(target);
  const info = await stat(root).catch(() => null);
  if (!info) throw new UserError(`Not a ZCode export: no readable manifest.json in ${name}`);
  const source = info.isDirectory() ? folderSource(root) : await openTransferFile(root, name);
  let manifest;
  try {
    manifest = JSON.parse((await source.readFile("manifest.json")).toString("utf8"));
  } catch {
    throw new UserError(`Not a ZCode export: no readable manifest.json in ${name}`);
  }
  if (manifest?.format !== FORMAT) {
    throw new UserError(`Not a ZCode export: manifest format is ${JSON.stringify(manifest?.format)}`);
  }
  const version = manifest.formatVersion;
  if (!Number.isInteger(version) || version < 1 || version > FORMAT_VERSION) {
    throw new UserError(`Unsupported export formatVersion ${JSON.stringify(version)} (this tool reads up to ${FORMAT_VERSION})`);
  }

  const listed = manifest.files ?? {};
  for (const [relPath, expected] of Object.entries(listed)) {
    assertSafeRelative(relPath);
    const bytes = await source.readFile(relPath).catch(() => {
      throw new UserError(`Export is incomplete: file listed in the manifest is missing (${relPath})`);
    });
    if (bytes.length !== expected.bytes || sha256(bytes) !== expected.sha256) {
      throw new UserError(`Export file does not match its manifest hash (${relPath})`, {
        detail: "The export was modified or damaged in transit. Export again and do not edit files inside the export.",
      });
    }
  }

  const warnings = [];
  for await (const relPath of source.listFiles()) {
    if (relPath === "manifest.json" || listed[relPath] || relPath.split("/").some((part) => TRANSIT_NOISE.has(part))) {
      continue;
    }
    warnings.push(`File not listed in the manifest was ignored: ${relPath}`);
  }

  return {
    root,
    manifest,
    warnings,
    filePath: (relPath) => join(root, relPath),
    readBytes: (relPath) => source.readFile(relPath),
    readJson: async (relPath) => JSON.parse((await source.readFile(relPath)).toString("utf8")),
    /** Every listed file below `prefix`, as paths relative to the archive root. */
    listFiles: (prefix) => Object.keys(listed).filter((relPath) => relPath.startsWith(prefix)).sort(),
  };
}

/** An export folder, read straight from disk. */
function folderSource(root) {
  return {
    readFile: (relPath) => readFile(join(root, relPath)),
    listFiles: async function* listFiles() {
      yield* walkFiles(root);
      yield "manifest.json";
    },
  };
}

async function* walkFiles(root, subdir = "") {
  for (const entry of await readdir(join(root, subdir), { withFileTypes: true })) {
    const relPath = subdir ? `${subdir}/${entry.name}` : entry.name;
    if (entry.isDirectory()) yield* walkFiles(root, relPath);
    else if (entry.isFile()) yield relPath;
  }
}

export function assertTaskId(taskId, where) {
  if (typeof taskId !== "string" || !TASK_ID_PATTERN.test(taskId)) {
    throw new UserError(`Invalid task id in ${where}: ${JSON.stringify(taskId)}`, {
      detail: "Task ids may only contain letters, digits, '_' and '-'.",
    });
  }
  return taskId;
}
