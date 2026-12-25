#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# ZCode Transfer for Linux desktops: starts the app, which opens in your default browser.
# It ends by itself, a minute after you close the tab.
#
# It needs something with Node.js inside to run it: ZCode itself (which has Node), or
# Node.js 22.13 or later. Nothing is installed, and nothing is written outside ZCode's own
# data folder and a private folder in your temporary files.
#
# Works from the folder it came in, and from where install.sh puts it.

here=$(cd "$(dirname "$0")" && pwd)
app=$here
[ -f "$app/bin/zcode-migrate.mjs" ] || app="${XDG_DATA_HOME:-$HOME/.local/share}/zcode-transfer"
if [ ! -f "$app/bin/zcode-migrate.mjs" ]; then
  echo "ZCode Transfer: its files are not beside this script, or where install.sh puts them. Unpack it again, or run install.sh." >&2
  exit 1
fi

reads_sqlite() { # reads_sqlite <runner> [environment for it]
  env ${2:-} "$1" -e 'try { require("node:sqlite") } catch (error) { process.exit(1) }' >/dev/null 2>&1
}

# First, a Node.js on this computer that can read ZCode's databases.
if command -v node >/dev/null 2>&1 && reads_sqlite node; then
  runner=$(command -v node)
else
  # Then ZCode itself, run as Node: where its packages put it, or where its own menu entry says.
  export ELECTRON_RUN_AS_NODE=1
  runner=""
  for candidate in /opt/ZCode/zcode /opt/ZCode/ZCode /opt/zcode/zcode /usr/bin/zcode /usr/local/bin/zcode; do
    if [ -x "$candidate" ]; then runner=$candidate; break; fi
  done
  if [ -z "$runner" ]; then
    for entry in "$HOME/.local/share/applications/zcode.desktop" /usr/local/share/applications/zcode.desktop /usr/share/applications/zcode.desktop; do
      [ -f "$entry" ] || continue
      # The first word of "Exec=…" is the program; what follows are its own arguments.
      line=$(sed -n 's/^Exec=//p' "$entry" | head -1)
      candidate=${line%%[[:space:]]*}
      if [ -x "$candidate" ]; then runner=$candidate; break; fi
    done
  fi
  # An old ZCode, or one that will not run this way, is as good as none.
  if [ -n "$runner" ] && ! reads_sqlite "$runner"; then runner=""; fi
fi

if [ -z "$runner" ]; then
  echo "ZCode Transfer needs ZCode, or Node.js 22.13 or later, on this computer." >&2
  echo "Install ZCode, or Node.js from https://nodejs.org/, then try again." >&2
  exit 1
fi

exec "$runner" "$app/bin/zcode-migrate.mjs" app "$@"
