#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# The CI pipeline. It runs entirely on this machine: no cloud service, no network.
# A release is cut only after this script passes.
#
#   1-3  the JavaScript tool: launcher, syntax, end-to-end suite (the reference)
#   4-5  the Swift engine and the Mac app: build, tests
#   6    both tools on the same data: their exports and imports must agree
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

step "1/6  launcher"
"$here/run.sh" --help >/dev/null
echo "run.sh resolves a runtime and starts the command line"

step "2/6  syntax"
for file in "$here"/bin/*.mjs "$here"/lib/*.mjs "$here"/test/*.mjs; do
  "$RUNTIME" --check "$file"
done
echo "every module parses"

step "3/6  end-to-end suite"
"$RUNTIME" "$here/test/e2e.mjs"

step "4/6  Swift build"
if ! command -v swift >/dev/null 2>&1; then
  echo "No Swift toolchain found. Install the Command Line Tools (xcode-select --install), which is what the Swift engine and the Mac app are built with." >&2
  exit 1
fi
quiet "The Swift build" swift build --package-path "$here/app" --build-tests
echo "engine, command line, app and their tests build"

step "5/6  Swift tests"
quiet "The Swift tests" swift test --package-path "$here/app"

step "6/6  the two tools on the same data"
"$here/app/Scripts/cross-check.sh"

printf '\nCI passed.\n'
