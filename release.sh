#!/bin/bash
# Build from the exact commit GitHub will tag, without touching the local app.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"

die() { echo "release: $*" >&2; exit 1; }
usage='Usage: ./release.sh MAJOR.MINOR.PATCH [--publish]'
[[ ${1:-} != --help ]] || { echo "$usage"; exit 0; }
[[ $# == 1 || ( $# == 2 && $2 == --publish ) ]] || die "$usage"
version=$1
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || die "$usage"
tag=v$version
commit=$(git rev-parse HEAD)
root=$PWD
out="$root/dist/$tag"
zip="jamjamjam-$version-macOS-universal.zip"
repo=jhsu/jamjamjam

check_publish() {
    [[ -z $(git status --porcelain) ]] || die "Commit or stash changes before publishing."
    [[ $(git rev-parse HEAD) == "$commit" ]] || die "HEAD changed during the build."
    remote=$(git ls-remote "https://github.com/$repo.git" refs/heads/main 'refs/tags/v*')
    [[ $(awk '$2=="refs/heads/main" {print $1}' <<< "$remote") == "$commit" ]] ||
        die "Push the release commit to $repo main first."
    latest=$(awk -F/ '$3 ~ /^v[0-9]+\.[0-9]+\.[0-9]+$/ {print $3}' <<< "$remote" | sort -V | tail -1)
    [[ "$latest" != "$tag" && $(printf '%s\n' "$latest" "$tag" | sort -V | tail -1) == "$tag" ]] ||
        die "Choose a version newer than $latest."
}

if [[ ${2:-} == --publish ]]; then
    check_publish
    gh auth status --hostname github.com
elif [[ -n $(git status --porcelain) ]]; then
    echo "Preview uses HEAD only; uncommitted changes are excluded." >&2
fi

echo "Building $tag from $commit"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/jamjamjam.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/src"
git archive "$commit" | tar -x -C "$tmp/src"
build=$(git rev-list --count "$commit")
cd "$tmp/src"
export MACOSX_DEPLOYMENT_TARGET=15.0 BLOOD_CPU=generic
blood check
blood test
blood lint
clang -fobjc-arc playback_test.m server.m movie.m master.m -framework CoreVideo -framework CoreMedia -framework CoreGraphics -framework ImageIO -framework AppKit -framework AVFoundation \
    -framework AudioToolbox -framework CoreAudio -framework CoreAudioKit \
    -framework CoreText -framework UniformTypeIdentifiers -o "$tmp/playback-test"
"$tmp/playback-test"

# Full LTO avoids undefined-symbol relocations in Blood's Intel object shards.
for arch in arm64 x86_64; do
    blood build --release --lto full --target "$arch-apple-darwin" -o "$tmp/$arch"
done
app="$tmp/jamjamjam.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp Info.plist "$contents/"
plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
plutil -replace CFBundleVersion -string "$build" "$contents/Info.plist"
cp fonts/* assets/AppIcon.icns LICENSE "$contents/Resources/"
toolchain="$HOME/.blood/default"
cp "$toolchain"/{THIRD-PARTY-NOTICES.md,UNICODE-LICENSE.txt} "$contents/Resources/"
cp "$toolchain/LICENSE" "$contents/Resources/Blood-LICENSE.txt"
lipo -create "$tmp/arm64" "$tmp/x86_64" -output "$contents/MacOS/jam"
codesign --force --sign - "$app"

cd "$tmp"
ditto -c -k --keepParent --norsrc jamjamjam.app "$zip"
ditto -x -k "$zip" unpack
codesign --verify --strict --deep --all-architectures unpack/jamjamjam.app
lipo unpack/jamjamjam.app/Contents/MacOS/jam -verify_arch arm64 x86_64
shasum -a 256 "$zip" > SHA256SUMS.txt
mkdir -p "$out"
cp "$zip" SHA256SUMS.txt "$out/"
echo "Verified $out/$zip"

if [[ ${2:-} == --publish ]]; then
    cd "$root"
    check_publish
    gh release create "$tag" --repo "github.com/$repo" --target "$commit" \
        --title "jamjamjam $version" --generate-notes --fail-on-no-commits \
        --notes "**macOS 15 or later · Apple Silicon and Intel**

Download **$zip**, unzip it and move jamjamjam.app to Applications.

This build is ad hoc signed and has not been notarized by Apple. If macOS blocks the first launch and you trust the download, choose **Open Anyway** in System Settings → Privacy & Security.

[Guide and keyboard shortcuts](https://github.com/$repo/blob/$tag/README.md)" \
        "$tmp/$zip" "$tmp/SHA256SUMS.txt"
fi
