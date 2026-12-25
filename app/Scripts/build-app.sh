#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

# Builds "ZCode Transfer.app" from source.
#
#   app/Scripts/build-app.sh            → app/.build/ZCode Transfer.app
#   app/Scripts/build-app.sh --open     → the same, then opens it
#
# Needs the Command Line Tools (swift, iconutil, codesign); Xcode is not required. The app is
# signed ad hoc: it runs on the Mac that built it, and on any Mac whose Gatekeeper is told to
# allow it. Handing it to other people needs a Developer ID signature and notarization, which
# in turn need Xcode's notarytool and an Apple Developer account.

set -eu
here=$(cd "$(dirname "$0")" && pwd)
package=$(cd "$here/.." && pwd)
version=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "$package/../package.json" | head -1)
[ -n "$version" ] || { echo "No version found in package.json" >&2; exit 1; }

name="ZCode Transfer"
app="$package/.build/$name.app"

echo "Building release binary"
(cd "$package" && swift build -c release --product ZCodeTransfer)

echo "Assembling $app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$package/.build/release/ZCodeTransfer" "$app/Contents/MacOS/$name"
sed "s/{{VERSION}}/$version/g" "$package/Resources/Info.plist" > "$app/Contents/Info.plist"
swift "$here/make-icon.swift" "$app/Contents/Resources/AppIcon.icns"

echo "Signing (ad hoc)"
/usr/bin/codesign --force --sign - --timestamp=none "$app" 2>&1 | grep -v "replacing existing signature" || true

plutil -lint "$app/Contents/Info.plist" > /dev/null
echo "Built $app (version $version)"
if [ "${1:-}" = "--open" ]; then
  open "$app"
fi
