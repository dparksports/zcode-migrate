// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { mkdir, readdir, readFile, rename, stat, writeFile } from "node:fs/promises";
import { basename, dirname, join, resolve } from "node:path";
import { crc32, deflateRawSync, inflateRawSync } from "node:zlib";
import { UserError } from "./errors.mjs";

/**
 * A whole export as one file, so that someone has exactly one thing to move.
 *
 * It is an ordinary zip archive with a top-level folder, read here without
 * extracting anything to disk: every entry is unpacked into memory, and only
 * entries the manifest lists are ever looked at. A file that is not a zip, or
 * that names a path outside the archive, is refused. The same file is written and
 * read by the Swift engine (`TransferFile.swift`); keep the two reading each
 * other's files.
 */
export const TRANSFER_EXTENSION = "zcodetransfer";

export function isTransferFile(path) {
  return path.toLowerCase().endsWith(`.${TRANSFER_EXTENSION}`);
}

/** "ZCode Transfer 2026-12-25.zcodetransfer", by the calendar of whoever runs this. */
export function suggestedTransferFileName(date = new Date()) {
  const pad = (n) => String(n).padStart(2, "0");
  const day = [date.getFullYear(), pad(date.getMonth() + 1), pad(date.getDate())].join("-");
  return `ZCode Transfer ${day}.${TRANSFER_EXTENSION}`;
}

/** Packs an export folder into one transfer file. The file is named after its top-level folder. */
export async function writeTransferFile(directory, file) {
  const root = resolve(directory);
  const folder = basename(file).replace(/\.[^.]*$/, "") || "ZCode Transfer";
  const names = await walkFiles(root);
  if (names.length === 0) throw new UserError(`The export folder ${root} is empty.`);

  const parts = [];
  const central = [];
  let offset = 0;
  for (const name of names) {
    const path = join(root, name);
    const bytes = await readFile(path);
    const modified = (await stat(path)).mtime;
    // Deflate only where it actually makes the file smaller.
    let method = 0;
    let stored = bytes;
    if (bytes.length > 0) {
      const compressed = deflateRawSync(bytes);
      if (compressed.length > 0 && compressed.length < bytes.length) {
        method = 8;
        stored = compressed;
      }
    }
    const entryName = Buffer.from(`${folder}/${name}`, "utf8");
    const { time, date } = dosDateTime(modified);
    const header = Buffer.alloc(30);
    header.writeUInt32LE(0x0403_4b50, 0);
    header.writeUInt16LE(20, 4); // version needed
    header.writeUInt16LE(0x0800, 6); // UTF-8 names
    header.writeUInt16LE(method, 8);
    header.writeUInt16LE(time, 10);
    header.writeUInt16LE(date, 12);
    header.writeUInt32LE(crc32(bytes), 14);
    header.writeUInt32LE(stored.length, 18);
    header.writeUInt32LE(bytes.length, 22);
    header.writeUInt16LE(entryName.length, 26);
    parts.push(header, entryName, stored);

    const record = Buffer.alloc(46);
    record.writeUInt32LE(0x0201_4b50, 0);
    record.writeUInt16LE(0x031e, 4); // made by: macOS, zip 3.0
    record.writeUInt16LE(20, 6);
    record.writeUInt16LE(0x0800, 8);
    record.writeUInt16LE(method, 10);
    record.writeUInt16LE(time, 12);
    record.writeUInt16LE(date, 14);
    record.writeUInt32LE(crc32(bytes), 16);
    record.writeUInt32LE(stored.length, 20);
    record.writeUInt32LE(bytes.length, 24);
    record.writeUInt16LE(entryName.length, 28);
    record.writeUInt32LE(offset, 42);
    central.push(record, entryName);
    offset += header.length + entryName.length + stored.length;
  }

  const directoryStart = offset;
  let directorySize = 0;
  for (const part of central) directorySize += part.length;
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x0605_4b50, 0);
  end.writeUInt16LE(names.length, 8);
  end.writeUInt16LE(names.length, 10);
  end.writeUInt32LE(directorySize, 12);
  end.writeUInt32LE(directoryStart, 16);

  await mkdir(dirname(resolve(file)), { recursive: true });
  // Written beside the file and moved into place, so that a failure leaves no half file behind.
  const temporary = `${file}.${process.pid}.part`;
  await writeFile(temporary, Buffer.concat([...parts, ...central, end]));
  await rename(temporary, file);
}

/**
 * Opens a transfer file. Nothing is extracted: entries are unpacked into memory when read.
 * `name` is how to name it in what goes wrong: where an app has a copy of somebody's file in a
 * private folder, the person knows the file by its own name, not by where the copy is.
 */
export async function openTransferFile(file, name = file) {
  let data;
  try {
    data = await readFile(file);
  } catch {
    throw new UserError(`No transfer file found at ${file}.`);
  }
  return readTransferData(data, name);
}

/** The zip reader, over bytes already in memory. Returns what an archive is read through. */
export function readTransferData(data, name = "The transfer file") {
  if (data.length < 22) throw new UserError(`${name} is not a transfer file: it is too short.`);
  // The end-of-central-directory record is at the end of the file, behind an optional comment.
  const lowest = Math.max(0, data.length - 22 - 65_535);
  let end = -1;
  for (let candidate = data.length - 22; candidate >= lowest; candidate -= 1) {
    if (data.readUInt32LE(candidate) === 0x0605_4b50) {
      end = candidate;
      break;
    }
  }
  if (end < 0) throw new UserError(`${name} is not a transfer file: it is not in the expected format.`);
  const total = data.readUInt16LE(end + 10);
  const directorySize = data.readUInt32LE(end + 12);
  let offset = data.readUInt32LE(end + 16);
  if (total === 0xffff || directorySize === 0xffff_ffff || offset === 0xffff_ffff) {
    throw new UserError(`${name} is too large for this version to read.`);
  }

  const entries = new Map();
  for (let n = 0; n < total; n += 1) {
    if (offset + 46 > data.length || data.readUInt32LE(offset) !== 0x0201_4b50) {
      throw new UserError(`${name} is damaged: its file index cannot be read.`);
    }
    const method = data.readUInt16LE(offset + 10);
    const compressedSize = data.readUInt32LE(offset + 20);
    const uncompressedSize = data.readUInt32LE(offset + 24);
    const nameLength = data.readUInt16LE(offset + 28);
    const extraLength = data.readUInt16LE(offset + 30);
    const commentLength = data.readUInt16LE(offset + 32);
    const localOffset = data.readUInt32LE(offset + 42);
    const entryName = data.subarray(offset + 46, offset + 46 + nameLength).toString("utf8");
    offset += 46 + nameLength + extraLength + commentLength;

    // The local header repeats the name with its own lengths; the data follows those.
    if (localOffset + 30 > data.length || data.readUInt32LE(localOffset) !== 0x0403_4b50) {
      throw new UserError(`${name} is damaged: an entry header cannot be read.`);
    }
    const start = localOffset + 30 + data.readUInt16LE(localOffset + 26) + data.readUInt16LE(localOffset + 28);
    if (start + compressedSize > data.length) throw new UserError(`${name} is damaged: an entry runs past the end of the file.`);
    // Refuse anything that tries to leave the archive before it is ever used.
    if (entryName.includes("\0")) throw new UserError(`${name} is not safe to read.`);
    // Folders other zip tools list on their own hold nothing.
    if (entryName.endsWith("/")) continue;
    entries.set(entryName, { method, start, compressedSize, uncompressedSize });
  }

  // The export sits inside one folder, so that unpacking it by hand gives one folder, not a scatter of files.
  const tops = new Set([...entries.keys()].map((entryName) => entryName.split("/")[0]));
  if (tops.size === 1 && [...entries.keys()].every((entryName) => entryName.includes("/"))) {
    const top = [...tops][0];
    const stripped = new Map([...entries].map(([entryName, entry]) => [entryName.slice(top.length + 1), entry]));
    return source(stripped, name, data);
  }
  return source(entries, name, data);
}

/** What an archive is read through, over the bytes of one transfer file. */
function source(entries, name, data) {
  return {
    listFiles: () => [...entries.keys()].sort(),
    readFile: async (relPath) => {
      const entry = entries.get(relPath);
      if (!entry) throw new UserError(`The transfer file ${name} has no entry named ${relPath}.`);
      const compressed = data.subarray(entry.start, entry.start + entry.compressedSize);
      if (entry.method === 0) return Buffer.from(compressed);
      if (entry.method !== 8) throw new UserError(`The transfer file ${name} uses a compression method this version cannot read.`);
      const output = inflateRawSync(compressed);
      if (output.length !== entry.uncompressedSize) throw new UserError(`A file inside the transfer file ${name} could not be unpacked.`);
      return output;
    },
  };
}

function dosDateTime(date) {
  const year = Math.max(1980, date.getFullYear()) - 1980;
  const time = (date.getHours() << 11) | (date.getMinutes() << 5) | (date.getSeconds() >> 1);
  const day = (year << 9) | ((date.getMonth() + 1) << 5) | date.getDate();
  return { time, date: day };
}

/** Every regular file below `root`, as paths relative to it, in sorted order. */
async function walkFiles(root, subdir = "") {
  const files = [];
  for (const entry of await readdir(join(root, subdir), { withFileTypes: true })) {
    const relPath = subdir ? `${subdir}/${entry.name}` : entry.name;
    if (entry.isDirectory()) files.push(...(await walkFiles(root, relPath)));
    else if (entry.isFile()) files.push(relPath);
  }
  return files.sort();
}
