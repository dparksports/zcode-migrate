#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# The CI pipeline. It runs entirely on this machine: no cloud service, no network.
# A release is cut only after this script passes.
#
#   1-3  the JavaScript tool: launcher, syntax, end-to-end suite (the reference)
#   4-5  the Swift engine and the Mac app: build, tests
#   6    both tools on the same data: their exports and imports must agree
#   7    the downloads for Windows and Ubuntu: built, and their launchers run as far as this
#        machine can take them, which is not a Windows or an Ubuntu computer
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/runtime.sh"
find_runtime
if [ -n "$RUNTIME_ENV" ]; then export $RUNTIME_ENV; fi

step() { printf '\n== %s ==\n' "$1"; }

# Runs a command with its output kept, so that the linker's notes about search paths (which
# come with every Swift build on a machine that has the Command Line Tools only) can be left
# out of the log without hiding a failure.
quiet() { # quiet <label> <command…>
  label=$1
  shift
  log=$(mktemp "${TMPDIR:-/tmp}/zcode-ci-log.XXXXXX")
  if "$@" > "$log" 2>&1; then
    grep -v "ld: warning\|search path" "$log" || true
    rm -f "$log"
  else
    cat "$log"
    rm -f "$log"
    echo "$label failed." >&2
    exit 1
  fi
}

step "1/7  launcher"
"$here/run.sh" --help >/dev/null
echo "run.sh resolves a runtime and starts the command line"

step "2/7  syntax"
for file in "$here"/bin/*.mjs "$here"/lib/*.mjs "$here"/lib/app/*.mjs "$here"/test/*.mjs "$here"/web/app.js; do
  "$RUNTIME" --check "$file"
done
echo "every module parses, the page's with them"

step "3/7  end-to-end suite"
"$RUNTIME" "$here/test/e2e.mjs"

step "4/7  Swift build"
if ! command -v swift >/dev/null 2>&1; then
  echo "No Swift toolchain found. Install the Command Line Tools (xcode-select --install), which is what the Swift engine and the Mac app are built with." >&2
  exit 1
fi
quiet "The Swift build" swift build --package-path "$here/app" --build-tests
echo "engine, command line, app and their tests build"

step "5/7  Swift tests"
quiet "The Swift tests" swift test --package-path "$here/app"

step "6/7  the two tools on the same data"
"$here/app/Scripts/cross-check.sh"

step "7/7  the downloads for Windows and Ubuntu"
packages=$(mktemp -d "${TMPDIR:-/tmp}/zcode-packages.XXXXXX")
trap 'rm -rf "$packages"' EXIT
version=$(sed -n 's/^  "version": *"\([^"]*\)".*/\1/p' "$here/package.json")
OUT="$packages/out" "$here/packages/make.sh" >/dev/null
for archive in "zcode-transfer-windows-$version.zip" "zcode-transfer-ubuntu-$version.tar.gz"; do
  [ -s "$packages/out/$archive" ] || { echo "$archive was not built." >&2; exit 1; }
done
echo "built zcode-transfer-windows-$version.zip and zcode-transfer-ubuntu-$version.tar.gz"
mkdir "$packages/windows" "$packages/ubuntu" "$packages/home"
unzip -q "$packages/out/zcode-transfer-windows-$version.zip" -d "$packages/windows"
tar -xzf "$packages/out/zcode-transfer-ubuntu-$version.tar.gz" -C "$packages/ubuntu"

# Windows runs a batch file only with its own line endings: on every line.
cr=$(printf '\r')
if LC_ALL=C grep -q "$cr" "$packages/windows/ZCode Transfer/ZCode Transfer.cmd" && ! LC_ALL=C grep -qv "$cr\$" "$packages/windows/ZCode Transfer/ZCode Transfer.cmd"; then
  echo "the Windows launcher keeps Windows line endings"
else
  echo "The Windows launcher lost its line endings." >&2
  exit 1
fi
for file in "bin/zcode-migrate.mjs" "lib/app/server.mjs" "web/index.html" "web/app.js" "web/app.css" "LICENSE" "NOTICE"; do
  [ -f "$packages/windows/ZCode Transfer/$file" ] && [ -f "$packages/ubuntu/zcode-transfer/$file" ] || { echo "$file is missing from a download." >&2; exit 1; }
done
echo "both downloads hold the command line's files, the page, the licence and the notice"

# The Ubuntu launcher, as far as this machine takes it. With a runtime that can read SQLite it
# reaches the app, whose own complaint about the unknown option is the proof that it started.
if [ "$RUNTIME" != node ]; then
  mkdir "$packages/bin"
  ln -s "$(command -v "$RUNTIME")" "$packages/bin/node"
  PATH="$packages/bin:$PATH"
fi
ubuntu="$packages/ubuntu/zcode-transfer"
sh -n "$ubuntu/zcode-transfer.sh" && sh -n "$ubuntu/install.sh"
output=$("$ubuntu/zcode-transfer.sh" --bogus 2>&1) && { echo "The Ubuntu launcher took an unknown option." >&2; exit 1; }
case $output in
  *"Unknown option --bogus"*) echo "the Ubuntu launcher starts the app" ;;
  *) printf 'The Ubuntu launcher did not reach the app:\n    %s\n' "$output" >&2; exit 1 ;;
esac
HOME="$packages/home" PREFIX="$packages/prefix" sh "$ubuntu/install.sh" >/dev/null
output=$("$packages/prefix/bin/zcode-transfer" --bogus 2>&1) && { echo "The installed launcher took an unknown option." >&2; exit 1; }
case $output in
  *"Unknown option --bogus"*) echo "the installed launcher starts the app too" ;;
  *) printf 'The installed launcher did not reach the app:\n    %s\n' "$output" >&2; exit 1 ;;
esac
HOME="$packages/home" "$packages/prefix/share/zcode-transfer/install.sh" --remove >/dev/null
[ ! -e "$packages/prefix/bin/zcode-transfer" ] || { echo "The installer did not take the app out." >&2; exit 1; }
echo "the installer puts it in, and takes it out"

printf '\nCI passed.\n'
