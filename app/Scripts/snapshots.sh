#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# Draws every screen of the app to images, light and dark, without opening a window:
#   app/preview/<screen>.png   both appearances side by side
#   app/preview/<screen>-light.png, -dark.png   each on its own
#
# Seeds a pair of "Macs" with the JavaScript suite (kept once, removed afterwards), drives the
# app's model through each screen with a scripted desktop, and draws what it shows. Nothing is
# read from or written to the ZCode data on this Mac.
#
#   app/Scripts/snapshots.sh [output folder]

set -eu
here=$(cd "$(dirname "$0")" && pwd)
package=$(cd "$here/.." && pwd)
repository=$(cd "$package/.." && pwd)
out="${1:-$package/preview}"

(cd "$package" && swift build --product Snapshots)

world=$(KEEP=1 "$repository/test.sh" 2>&1 | sed -n 's/^Kept //p' | tail -1)
if [ -z "$world" ]; then
  echo "The JavaScript suite did not finish; its output is above." >&2
  exit 1
fi
trap 'rm -rf "$world"' EXIT

rm -rf "$out"
"$package/.build/debug/Snapshots" "$world" "$out"
