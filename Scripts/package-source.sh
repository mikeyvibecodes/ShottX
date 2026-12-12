#!/bin/bash
# Only export the files needed to build, test and use Shottx.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
build=$(plutil -extract CFBundleVersion raw Resources/Info.plist)
[[ $version =~ ^[0-9]+(\.[0-9]+)*$ && $build =~ ^[0-9]+$ ]] || exit 1
name="Shottx-$version-$build"
mkdir -p v2
work=$(mktemp -d "$PWD/.build-source.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
stage="$work/$name"
mkdir "$stage"

include() {
    local file=$1
    if [[ ! -f $file || -L $file ]]; then
        echo "Missing or linked source file: $file" >&2
        exit 1
    fi
    mkdir -p "$stage/$(dirname "$file")"
    if [[ $file == *.sh ]]; then
        install -m 755 "$file" "$stage/$file"
    else
        install -m 644 "$file" "$stage/$file"
    fi
}

for file in LICENSE Package.swift .gitignore .swift-format README.md \
    Docs/{Automation,Installation,Release,Shortcuts}.md \
    Docs/AI/{README,Contributing,Engineering}.md \
    Resources/{Info.plist,Shottx.icns,"Before Installing.txt"} \
    Scripts/*.sh Scripts/*.swift Sources/Shottx/*.swift \
    Sources/Shottx/Diagnostics/*.swift Tests/ShottxTests/*.swift; do
    include "$file"
done
# Include no Finder metadata, session logs, working binaries or reference files.
(
    cd "$work"
    LC_ALL=C find "$name" -type f | LC_ALL=C sort | zip -q -X "$name-source.zip" -@
    unzip -tq "$name-source.zip"
)
mv "$work/$name-source.zip" "v2/$name-source.zip"
shasum -a 256 "v2/$name-source.zip"
