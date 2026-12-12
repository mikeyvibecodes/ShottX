#!/bin/bash
# Check the installer without opening the app or registering it for launch.
set -euo pipefail
cd "$(dirname "$0")/.."
output=${SHOTTX_OUTPUT_DIR:-$PWD}
[[ $output == /* ]] || output="$PWD/$output"
while [[ $output != / && $output == */ ]]; do output=${output%/}; done
app="$output/Shottx.app"
dmg="$output/Shottx.dmg"
if [[ -L $output || -L $app || -L $dmg || ! -d $app || ! -f $dmg ]]; then
    echo "Expected a directory, app and disk image without symlinks at $output" >&2
    exit 1
fi

mount=$(mktemp -d "${TMPDIR:-/tmp}/ShottxInstaller.XXXXXXXX")
attached=false
cleanup() {
    if $attached; then
        hdiutil detach -quiet "$mount" || { echo "Could not detach $mount" >&2; exit 1; }
    fi
    rmdir "$mount"
}
trap cleanup EXIT
hdiutil verify -quiet "$dmg"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$dmg"
attached=true
test -d "$mount/Shottx.app" && test ! -L "$mount/Shottx.app" || exit 1
codesign --verify --deep --strict "$mount/Shottx.app"
diff -qr "$app" "$mount/Shottx.app"
cmp LICENSE "$mount/Shottx.app/Contents/Resources/LICENSE.txt"
cmp "Resources/Before Installing.txt" "$mount/Before Installing.txt"
test "$(readlink "$mount/Applications")" = /Applications
echo "PASS installer signature, app contents, GPL license, shortcut warning and Applications link"
