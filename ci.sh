#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# The CI pipeline. It runs entirely on this machine: no cloud service, no network.
# A release is cut only after this script passes.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/runtime.sh"
find_runtime
if [ -n "$RUNTIME_ENV" ]; then export $RUNTIME_ENV; fi

step() { printf '\n== %s ==\n' "$1"; }

step "1/3  launcher"
"$here/run.sh" --help >/dev/null
echo "run.sh resolves a runtime and starts the command line"

step "2/3  syntax"
for file in "$here"/bin/*.mjs "$here"/lib/*.mjs "$here"/test/*.mjs; do
  "$RUNTIME" --check "$file"
done
echo "every module parses"

step "3/3  end-to-end suite"
"$RUNTIME" "$here/test/e2e.mjs"

printf '\nCI passed.\n'
