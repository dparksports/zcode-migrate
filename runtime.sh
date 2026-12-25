# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# Shared by run.sh and test.sh: locates a runtime that has node:sqlite.
#
# Sets RUNTIME (executable) and RUNTIME_ENV (extra env assignments, may be empty).
find_runtime() {
  if command -v node >/dev/null 2>&1 && node -e 'require("node:sqlite")' >/dev/null 2>&1; then
    RUNTIME=node
    RUNTIME_ENV=""
    return 0
  fi
  # The Node bundled with the ZCode desktop app (Electron in Node mode) is how ZCode
  # itself runs its CLI, so it is present on any Mac that has ZCode.
  local app="${ZCODE_APP_PATH:-/Applications/ZCode.app/Contents/MacOS/ZCode}"
  if [ -x "$app" ]; then
    RUNTIME="$app"
    RUNTIME_ENV="ELECTRON_RUN_AS_NODE=1"
    return 0
  fi
  echo "zcode-migrate: no Node 24+ found. Install Node, or set ZCODE_APP_PATH to the ZCode executable." >&2
  return 127
}
