#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# Cross-checks the two implementations of the tool on the same data.
#
# The JavaScript tool is the reference (its suite is test/e2e.mjs). The Mac app is built on the
# Swift engine, so this script confirms that the two agree:
#
#   1. Run the JavaScript suite once, keeping its fully seeded pair of "Macs".
#   2. Export the old Mac with both tools: every file must be byte-identical, and so must the
#      printed report.
#   3. Import each tool's export with each tool into identical fresh targets: the resulting
#      databases must match row for row, and so must the printed report and the files written
#      into the backup folder.
#   4. The same with the export as one transfer file: each tool writes one, what is inside
#      must be the same, and each tool must import the other's file exactly as its own.
#
# What is allowed to differ, and is masked before comparing: the time stamps the tools take while
# they run, the folder each import writes into, and the revision ids ZCode's own trigger mints.
# The -wal/-shm files beside the databases are ignored: Apple's system SQLite, which the Swift
# tool links against, keeps them (empty) after the last close, while the SQLite inside ZCode's
# runtime deletes them. ZCode opens either layout.
#
# Needs the ZCode app (for the JavaScript runtime, see runtime.sh), git, sqlite3, and a debug
# build of the Swift tool (cd app && swift build --product zcode-migrate).
# KEEP=1 leaves the work folders in place.

set -eu
here=$(cd "$(dirname "$0")" && pwd)
repository=$(cd "$here/../.." && pwd)
swift_tool="$repository/app/.build/debug/zcode-migrate"
if [ ! -x "$swift_tool" ]; then
  echo "Build the Swift tool first: (cd app && swift build --product zcode-migrate)" >&2
  exit 1
fi

# Canonical paths, without the doubled slash a trailing slash in TMPDIR would produce.
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/zcode-cross-check.XXXXXX")" && pwd -P)
world=""
cleanup() {
  if [ -z "${KEEP:-}" ]; then
    [ -z "$world" ] || rm -rf "$world"
    rm -rf "$work"
  fi
}
trap cleanup EXIT

fail=0
same() { # same <what> <expected> <actual>; either may be a file or a process substitution
  if diff -u "$2" "$3" > "$work/.diff" 2>&1; then
    echo "  same    $1"
  else
    echo "  DIFFER  $1"
    sed 's/^/          /' "$work/.diff" | head -40
    fail=1
  fi
}

hashes() { # hashes <export folder>: every exported file but the manifest, with its hash
  (cd "$1" && find . -type f ! -name manifest.json | sort | while read -r file; do shasum -a 256 "$file"; done)
}

# Each run has its own folder, and each export its own; everything else must be the same.
mask_paths() {
  sed -E "s#$work/t[0-9]+/#TARGET/#g; s#$work/(js|swift)/#EXPORT/#g; s#[0-9]{8}-[0-9]{6}-[0-9a-f]{8}#STAMP#g; s#[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z#TIME#g"
}

echo "== 1. Seeding two Macs with the JavaScript suite"
# Kept exactly as the suite reports it: the paths recorded in its databases are spelled this way.
world=$(KEEP=1 "$repository/test.sh" 2>&1 | sed -n 's/^Kept //p' | tail -1)
if [ -z "$world" ]; then
  echo "The JavaScript suite did not finish; its output is above." >&2
  KEEP=1 exit 1
fi
echo "  $world"
old="$world/old-mac"
# The suite ends with the old Mac's folders gone. Put them back for the export, one of them a
# repository with a remote, so that the export has existing folders and a remote to record.
mkdir -p "$old/alpha-extra" "$old/beta" "$old/removed-repo"
git init -q "$old/alpha"
git -C "$old/alpha" remote add origin git@example.com:anna/alpha.git

# The transfer file is named the same by both tools: its name becomes the folder inside it.
file="ZCode Transfer 2026-12-25.zcodetransfer"

echo "== 2. Exporting the old Mac with both tools"
"$repository/run.sh" export --zcode-home "$old/.zcode" --out "$work/js/export" --include-automations > "$work/export-js.txt"
"$swift_tool" export --zcode-home "$old/.zcode" --out "$work/swift/export" --include-automations > "$work/export-swift.txt"
"$repository/run.sh" export --zcode-home "$old/.zcode" --out "$work/js/export-metadata" --metadata-only > "$work/export-metadata-js.txt"
"$swift_tool" export --zcode-home "$old/.zcode" --out "$work/swift/export-metadata" --metadata-only > "$work/export-metadata-swift.txt"
"$repository/run.sh" export --zcode-home "$old/.zcode" --out "$work/js/$file" --include-automations > "$work/file-js.txt"
"$swift_tool" export --zcode-home "$old/.zcode" --out "$work/swift/$file" --include-automations > "$work/file-swift.txt"

for name in export export-metadata; do
  echo "  $name"
  same "every exported file, byte for byte" <(hashes "$work/js/$name") <(hashes "$work/swift/$name")
  same "the manifest, apart from the time it was written" <(grep -v '"createdAt"' "$work/js/$name/manifest.json") <(grep -v '"createdAt"' "$work/swift/$name/manifest.json")
  same "the printed report" <(sed "s#$work/js/#DIR/#g" "$work/$name-js.txt") <(sed "s#$work/swift/#DIR/#g" "$work/$name-swift.txt")
done

echo "  one transfer file"
unpacked="$work/unpacked"; rm -rf "$unpacked"
mkdir -p "$unpacked/js" "$unpacked/swift"
ditto -x -k "$work/js/$file" "$unpacked/js"
ditto -x -k "$work/swift/$file" "$unpacked/swift"
same "what is inside the file, byte for byte" <(hashes "$unpacked/js/ZCode Transfer 2026-12-25") <(hashes "$unpacked/swift/ZCode Transfer 2026-12-25")
same "the manifest inside it, apart from the time it was written" <(grep -v '"createdAt"' "$unpacked/js/ZCode Transfer 2026-12-25/manifest.json") <(grep -v '"createdAt"' "$unpacked/swift/ZCode Transfer 2026-12-25/manifest.json")
same "the printed report" <(mask_paths < "$work/file-js.txt") <(mask_paths < "$work/file-swift.txt")

echo "== 3. Importing each export with each tool"
# On a new Mac the old folders do not exist; that is what makes a tool fall back to the git remote.
rm -rf "$old/alpha" "$old/alpha-extra" "$old/beta" "$old/removed-repo"
now_ms=$(( $(date +%s) * 1000 ))
run_import() { # run_import <run> <tool: js|swift> <export: js|swift> <export folder|file name>
  local run="$1" target="$work/t$1/new-mac"
  rm -rf "$work/t$run"; mkdir -p "$work/t$run"; cp -R "$world/new-mac" "$target"; mkdir -p "$target/beta2"
  local maps="--map $old/beta=$target/beta2 --map $old/alpha-extra=$target/alpha-extra --map $old/removed-repo=$target/removed-repo"
  # shellcheck disable=SC2086
  if [ "$2" = js ]; then
    "$repository/run.sh" import --archive "$work/$3/$4" --zcode-home "$target/.zcode" $maps --apply --allow-running > "$work/import-$run.txt" 2>&1 || show_failure "$run"
  else
    "$swift_tool" import --archive "$work/$3/$4" --zcode-home "$target/.zcode" $maps --apply --allow-running > "$work/import-$run.txt" 2>&1 || show_failure "$run"
  fi
}
show_failure() { echo "Import $1 did not apply:"; sed 's/^/    /' "$work/import-$1.txt"; KEEP=1 exit 1; }
run_import 1 js js export
run_import 2 swift js export
run_import 3 js swift export
run_import 4 swift swift export
# The same through the transfer files: each tool reading the other's, and its own.
run_import 5 js js "$file"
run_import 6 swift js "$file"
run_import 7 js swift "$file"
run_import 8 swift swift "$file"

# A 13-digit number around "now" is a time stamp the tool took while it ran.
thirteen="[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]"
# Which export was read (a folder, or one tool's transfer file or the other's) is allowed to differ.
mask() { # stdin: a database dump, a report or a backup description
  mask_paths | sed -E 's/[0-9a-f]{32}/REVISION/g; s#^(  Export:  ).+  \(ZCode #\1EXPORT  (ZCode #; s#("path": ")EXPORT/[^"]*"#\1EXPORT/-"#' | awk -v lo=$((now_ms - 3600000)) -v hi=$((now_ms + 3600000)) -v digits="$thirteen" '{
    line = $0; out = ""
    while (match(line, digits)) {
      value = substr(line, RSTART, RLENGTH) + 0
      out = out substr(line, 1, RSTART - 1) ((value >= lo && value <= hi) ? "NOW" : substr(line, RSTART, RLENGTH))
      line = substr(line, RSTART + RLENGTH)
    }
    print out line
  }'
}
dump() { sqlite3 "$work/t$1/new-mac/.zcode/$2" .dump | mask; }
backup_files() { cat "$work"/t$1/new-mac/.zcode/import-backups/*/"$2" | mask; }

reference="$work/reference"; mkdir -p "$reference"
for store in v2/tasks-index.sqlite cli/db/db.sqlite; do
  dump 1 "$store" > "$reference/$(basename "$store").sql"
done
mask < "$work/import-1.txt" > "$reference/import.txt"
for file in import-report.json backup.json; do
  backup_files 1 "$file" | sed -E 's#("createdAt"|"backupDir"): "[^"]*"#\1: "-"#' > "$reference/$file"
done

for run in 2 3 4 5 6 7 8; do
  case $run in
    2) what="the Swift tool importing the JavaScript export";;
    3) what="the JavaScript tool importing the Swift export";;
    4) what="the Swift tool importing the Swift export";;
    5) what="the JavaScript tool importing its own transfer file";;
    6) what="the Swift tool importing the JavaScript transfer file";;
    7) what="the JavaScript tool importing the Swift transfer file";;
    8) what="the Swift tool importing its own transfer file";;
  esac
  echo "  run $run, $what, against run 1 (the reference)"
  for store in v2/tasks-index.sqlite cli/db/db.sqlite; do
    same "$(basename "$store"), row for row" "$reference/$(basename "$store").sql" <(dump $run "$store")
  done
  same "the printed report" "$reference/import.txt" <(mask < "$work/import-$run.txt")
  for file in import-report.json backup.json; do
    same "$file" "$reference/$file" <(backup_files $run "$file" | sed -E 's#("createdAt"|"backupDir"): "[^"]*"#\1: "-"#')
  done
done

if [ "$fail" -eq 0 ]; then
  echo "The two tools agree."
  [ -z "${KEEP:-}" ] || echo "Kept $work and $world"
else
  echo "The tools differ; see above." >&2
  echo "Kept $work and $world" >&2
  KEEP=1
  exit 1
fi
