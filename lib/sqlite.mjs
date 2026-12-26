// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { mkdir } from "node:fs/promises";
import { dirname } from "node:path";
import { DatabaseSync, backup } from "node:sqlite";

/**
 * Opens a database strictly read-only. Every access to a live ZCode store goes
 * through this; the tool never holds a write handle on a database it did not
 * create itself (snapshots, sandboxes, import backups).
 */
export function openReadOnly(path) {
  const db = new DatabaseSync(path, { readOnly: true });
  // Belt and braces: `readOnly` is ignored by Node versions that predate the
  // option, whereas query_only is enforced by SQLite itself on every statement.
  db.exec("PRAGMA query_only = ON");
  return db;
}

/**
 * Consistent copy of a possibly live WAL-mode database through SQLite's online
 * backup API, the same primitive ZCode's migration runner uses. Copying the
 * files instead would tear a checkpoint in flight.
 */
export async function snapshotDatabase(sourcePath, targetPath) {
  await mkdir(dirname(targetPath), { recursive: true });
  const source = openReadOnly(sourcePath);
  try {
    await backup(source, targetPath);
  } finally {
    source.close();
  }
  return targetPath;
}

export function listTables(db) {
  return db
    .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
    .all()
    .map((row) => row.name);
}

/** Column names in declaration order, or an empty array when the table is absent. */
/**
 * Column names in declaration order, or an empty array when the table is
 * absent. `schema` names an attached database ("main" or "cli").
 */
export function tableColumns(db, schema, table) {
  return db
    .prepare(`PRAGMA ${quoteIdent(schema)}.table_info(${quoteIdent(table)})`)
    .all()
    .map((column) => column.name);
}

export function tableExists(db, schema, table) {
  return (
    db
      .prepare(`SELECT 1 FROM ${quoteIdent(schema)}.sqlite_master WHERE type = 'table' AND name = ?`)
      .get(table) !== undefined
  );
}

/** Rows from `table` whose `column` is in `values`, chunked to stay under SQLite's variable limit. */
export function rowsWhereIn(db, schema, table, column, values) {
  const rows = [];
  const sql = `SELECT * FROM ${quoteIdent(schema)}.${quoteIdent(table)} WHERE ${quoteIdent(column)} IN (%s)`;
  for (let offset = 0; offset < values.length; offset += 500) {
    const chunk = values.slice(offset, offset + 500);
    const statement = db.prepare(sql.replace("%s", chunk.map(() => "?").join(", ")));
    rows.push(...statement.all(...chunk));
  }
  return rows;
}

/** The columns of `row` that exist on the target table, plus the ones that had to be dropped. */
export function intersectColumns(row, targetColumns) {
  const present = new Set(targetColumns);
  const kept = Object.keys(row).filter((column) => present.has(column));
  const dropped = Object.keys(row).filter((column) => !present.has(column));
  return { kept, dropped };
}

/** A plain INSERT: constraint violations surface to the caller, which rolls the whole import back. */
export function insertRow(db, schema, table, row, kept) {
  const columns = kept.map(quoteIdent).join(", ");
  const placeholders = kept.map(() => "?").join(", ");
  return db
    .prepare(`INSERT INTO ${quoteIdent(schema)}.${quoteIdent(table)} (${columns}) VALUES (${placeholders})`)
    .run(...kept.map((column) => row[column]));
}

/** A plain UPDATE of the columns in `changes`, for the rows where every column in `where` holds the value given. */
export function updateRow(db, schema, table, changes, where) {
  const set = Object.keys(changes).map((column) => `${quoteIdent(column)} = ?`);
  const condition = Object.keys(where).map((column) => `${quoteIdent(column)} = ?`);
  return db
    .prepare(`UPDATE ${quoteIdent(schema)}.${quoteIdent(table)} SET ${set.join(", ")} WHERE ${condition.join(" AND ")}`)
    .run(...Object.values(changes), ...Object.values(where));
}

export function countRows(db, schema, table) {
  return db.prepare(`SELECT count(*) AS n FROM ${quoteIdent(schema)}.${quoteIdent(table)}`).get().n;
}

/** Asks, as often as needed, whether `table` has a row whose `column` holds the value given. */
export function lookup(db, schema, table, column) {
  const statement = db.prepare(`SELECT 1 FROM ${quoteIdent(schema)}.${quoteIdent(table)} WHERE ${quoteIdent(column)} = ?`);
  return (value) => statement.get(value) !== undefined;
}

/** A trusted identifier (validated by the caller), quoted for SQLite. */
export function quoteIdent(name) {
  return `"${String(name).replace(/"/g, '""')}"`;
}
