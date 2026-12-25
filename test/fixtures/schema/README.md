# Schema fixtures

`tasks-index.sql` and `cli-db.sql` are the table, index and trigger definitions
of the two ZCode databases as installed by ZCode 0.18.4, captured with
`sqlite3 <database> -readonly .schema`. They contain no rows.

The end-to-end tests build throwaway databases from them, so the tests exercise
the real schema — including its purge-guard, sequence-autofill and
organization-revision triggers — without reading any data directory.

They are ZCode's material, not this project's: Copyright 2026 Z.AI Co., Ltd,
Apache License 2.0. See `NOTICE` at the repository root.

To refresh after a ZCode upgrade (keep the two `SPDX` lines at the top):

    sqlite3 ~/.zcode/v2/tasks-index.sqlite -readonly .schema | grep -v "CREATE TABLE sqlite_sequence" > tasks-index.sql
    sqlite3 ~/.zcode/cli/db/db.sqlite      -readonly .schema | grep -v "CREATE TABLE sqlite_sequence" > cli-db.sql

`sqlite_sequence` is an internal table that newer `sqlite3` builds include in
`.schema`; SQLite creates it itself and refuses a hand-written `CREATE` for it.
