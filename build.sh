#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"
app="jamjamjam.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp fonts/* "$app/Contents/Resources/"
blood build -o "$app/Contents/MacOS/jam"
codesign --force --sign - "$app"