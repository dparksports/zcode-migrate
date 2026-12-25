#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# Puts ZCode Transfer where Ubuntu keeps apps of your own. No administrator password is needed.
#
#   ./install.sh            installs it for you, and adds it to your Activities
#   ./install.sh --remove   takes it out again
#
# Set PREFIX to install somewhere else, for all users: sudo PREFIX=/usr/local ./install.sh
# Run from the installed copy (…/share/zcode-transfer/install.sh), it acts on that install.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
prefix=${PREFIX:-}
if [ -z "$prefix" ]; then
  case "$here" in
    */share/zcode-transfer) prefix=$(cd "$here/../.." && pwd) ;;
    *) prefix=$HOME/.local ;;
  esac
fi
target=$prefix/share/zcode-transfer
icon=$prefix/share/icons/hicolor/scalable/apps/zcode-transfer.svg
entry=$prefix/share/applications/zcode-transfer.desktop

case "${1:-}" in
  --remove)
    if [ ! -d "$target" ] && [ ! -e "$prefix/bin/zcode-transfer" ]; then
      echo "ZCode Transfer is not installed under $prefix." >&2
      exit 1
    fi
    # This script may be the one being taken out: the shell has read what it needs by now.
    rm -rf "$target" "$prefix/bin/zcode-transfer" "$entry" "$icon"
    update-desktop-database "$prefix/share/applications" 2>/dev/null || true
    echo "ZCode Transfer is taken out."
    exit 0
    ;;
  "") ;;
  *)
    echo "usage: ./install.sh [--remove]" >&2
    exit 1
    ;;
esac

for folder in "$target" "$prefix/bin" "$(dirname "$entry")" "$(dirname "$icon")"; do
  mkdir -p "$folder"
done
rm -rf "$target"
mkdir -p "$target"
for item in bin lib web LICENSE NOTICE "HOW TO USE.txt" zcode-transfer.sh install.sh zcode-transfer.desktop; do
  cp -R "$here/$item" "$target/"
done
chmod +x "$target/zcode-transfer.sh"

# The launcher beside your other commands, and the entry your Activities show.
printf '#!/bin/sh\nexec "%s/zcode-transfer.sh" "$@"\n' "$target" > "$prefix/bin/zcode-transfer"
chmod +x "$prefix/bin/zcode-transfer"
sed "s|^Exec=.*|Exec=$prefix/bin/zcode-transfer|" "$here/zcode-transfer.desktop" > "$entry"
cp "$here/zcode-transfer.svg" "$icon"
update-desktop-database "$prefix/share/applications" 2>/dev/null || true

echo "Installed. Start ZCode Transfer from your Activities, or run: zcode-transfer"
echo "To take it out again: $target/install.sh --remove"
