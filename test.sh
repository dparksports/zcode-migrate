#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# Runs the end-to-end suite in a throwaway directory. KEEP=1 keeps it, ONLY=IMP03
# runs a subset. See test/e2e.mjs.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/runtime.sh"
find_runtime
exec env $RUNTIME_ENV "$RUNTIME" "$here/test/e2e.mjs"
