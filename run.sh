#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/runtime.sh"
find_runtime
exec env $RUNTIME_ENV "$RUNTIME" "$here/bin/zcode-migrate.mjs" "$@"
