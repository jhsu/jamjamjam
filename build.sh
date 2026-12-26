#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"
app="jamjamjam.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp fonts/* assets/AppIcon.icns "$app/Contents/Resources/"
# Swapped in whole, so a copy that is running is left alone.
blood build -o "$app/Contents/MacOS/jam.new"
mv -f "$app/Contents/MacOS/jam.new" "$app/Contents/MacOS/jam"
codesign --force --sign - "$app"