#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && ${1:-} != --dmg ) ]]; then
    echo "Usage: Scripts/build.sh [--dmg]" >&2
    exit 2
fi

# Resolve relative output paths from the project root in all three scripts.
output=${SHOTTX_OUTPUT_DIR:-$PWD}
[[ $output == /* ]] || output="$PWD/$output"
while [[ $output != / && $output == */ ]]; do output=${output%/}; done
target="$output/Shottx.app"
dmg="$output/Shottx.dmg"
check_targets() {
    if [[ -L $output || -L $target || -L $dmg ]]; then
        echo "Refusing symlink output directory, app or disk image in $output" >&2
        exit 1
    fi
    if [[ ( -e $target && ! -d $target ) || ( -e $dmg && ! -f $dmg ) ]]; then
        echo "Expected an app directory and a regular disk image in $output" >&2
        exit 1
    fi
}
check_targets
mkdir -p "$output"

swift build -c release -j 6 -Xswiftc -Osize
bin_dir="$(swift build -c release --show-bin-path)"
if [[ ! -s Resources/Shottx.icns || Scripts/Icon.swift -nt Resources/Shottx.icns ]]; then
    swift Scripts/Icon.swift
fi

# Stage on the destination filesystem so both bundle moves are renames.
stage="$(mktemp -d "$output/.shottx-package.XXXXXXXX")"
published=false
cleanup() {
    if [[ -d $stage/previous.app && $published == false ]]; then
        if [[ -e $target || -L $target ]] || ! mv "$stage/previous.app" "$target"; then
            echo "Could not restore $target. Previous app saved at $stage/previous.app" >&2
            return 1
        fi
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
volume="$stage/volume"
app="$volume/Shottx.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin_dir/Shottx" "$app/Contents/MacOS/Shottx"
strip -x "$app/Contents/MacOS/Shottx"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/Shottx.icns "$app/Contents/Resources/Shottx.icns"
install -m 644 LICENSE "$app/Contents/Resources/LICENSE.txt"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --deep --strict --verbose=2 "$app"

if [[ ${1:-} == --dmg ]]; then
    install -m 644 "Resources/Before Installing.txt" "$volume/Before Installing.txt"
    ln -s /Applications "$volume/Applications"
    hdiutil create -volname Shottx -srcfolder "$volume" -fs HFS+ -format UDZO "$stage/Shottx.dmg"
    hdiutil verify "$stage/Shottx.dmg"
fi

check_targets
if [[ ${1:-} == --dmg ]]; then
    mv -f "$stage/Shottx.dmg" "$dmg"
    echo "Created $dmg"
fi
if [[ -d $target ]] && diff -qr "$app" "$target" >/dev/null; then
    echo "Unchanged $target"
    exit 0
fi
if [[ -d $target ]]; then
    mv "$target" "$stage/previous.app"
fi
mv "$app" "$target"
published=true
echo "Created $target"
