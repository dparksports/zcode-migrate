#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# Builds the two downloads for the computers that have no app of their own: a zip for
# Windows and a tarball for Ubuntu. Each holds a launcher, a short guide, and the command
# line's own files (bin/, lib/, web/), which the launcher starts in your browser.
#
#   packages/make.sh            writes dist/zcode-transfer-<system>-<version>.<zip|tar.gz>
#   OUT=<folder> packages/make.sh
#
# Nothing is compiled: the files are the ones in the repository. Needs `zip`, `tar` and `perl`.

set -eu
repository=$(cd "$(dirname "$0")/.." && pwd)
out=${OUT:-$repository/dist}
version=$(sed -n 's/^  "version": *"\([^"]*\)".*/\1/p' "$repository/package.json")
if [ -z "$version" ]; then
  echo "No version found in $repository/package.json" >&2
  exit 1
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/zcode-package.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$out"

# gather <staging folder> <system: windows|ubuntu>: the files both packages share, and that system's own.
gather() {
  mkdir -p "$1"
  for item in bin lib web LICENSE NOTICE; do
    cp -R "$repository/$item" "$1/"
  done
  find "$1" -name '.DS_Store' -delete
  for item in "$repository/packages/$2"/*; do
    cp -R "$item" "$1/"
  done
}

windows="$work/ZCode Transfer"
gather "$windows" windows
# Windows runs a batch file only with its own line endings, whatever git or an editor did to it.
perl -pi -e 's/\r?\n\z/\r\n/' "$windows/ZCode Transfer.cmd" "$windows/HOW TO USE.txt"
(cd "$work" && zip -q -r -X "$out/zcode-transfer-windows-$version.zip" "ZCode Transfer" -x '.*' '*/.*')
echo "$out/zcode-transfer-windows-$version.zip"

ubuntu="$work/zcode-transfer"
gather "$ubuntu" ubuntu
chmod +x "$ubuntu/zcode-transfer.sh" "$ubuntu/install.sh"
# The archive keeps the executable bits, so that it runs as it is after unpacking.
tar -czf "$out/zcode-transfer-ubuntu-$version.tar.gz" -C "$work" zcode-transfer
echo "$out/zcode-transfer-ubuntu-$version.tar.gz"
