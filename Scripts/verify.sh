#!/bin/bash
# Run a clean local verification against the actual signed bundle. The optional
# capture check requires the user's consent and a visible designated display.
set -euo pipefail
cd "$(dirname "$0")/.."

display=--built-in
if [[ ${1:-} == --external ]]; then display=--external; shift; fi
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --live ) ]]; then
    echo "Usage: Scripts/verify.sh [--external] [--live]" >&2
    exit 2
fi

# Avoid presenting test windows on an unattended, locked desktop.
xcrun swift -e 'import CoreGraphics
if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
    session["CGSSessionScreenIsLocked"] as? Bool == true {
    print("SKIP Native checks require an unlocked desktop")
    exit(2)
}'

output=${SHOTTX_OUTPUT_DIR:-$PWD}
[[ $output == /* ]] || output="$PWD/$output"
while [[ $output != / && $output == */ ]]; do output=${output%/}; done
app="$output/Shottx.app"
dmg="$output/Shottx.dmg"
if [[ -L $output || -L $app || -L $dmg || ! -d $app || ! -f $dmg ]]; then
    echo "Expected a directory, app and disk image without symlinks at $output" >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
plutil -lint "$app/Contents/Info.plist"
hdiutil verify -quiet "$dmg"
mkdir -p .build/verification
# launchd may be unable to open standard streams inside a protected Documents folder.
work=$(mktemp -d "${TMPDIR:-/tmp}/shottx-qa.XXXXXXXX")
report="$PWD/.build/verification/$(basename "$work")"
trap 'mv "$work" "$report"; echo "Evidence saved in $report"' EXIT
shasum -a 256 "$app/Contents/MacOS/Shottx" "$dmg" > "$work/build.sha256"

Scripts/test.sh > "$work/xctest.log" 2>&1 || { tail -20 "$work/xctest.log"; exit 1; }
if grep -Ei 'Test Case .* skipped|: Test skipped|[1-9][0-9]* (tests? )?skipped' "$work/xctest.log"; then
    echo "XCTest skipped tests" >&2
    exit 1
fi
grep -A 1 "^Test Suite 'All tests' passed" "$work/xctest.log" |
    grep -E '^[[:space:]]*Executed [1-9][0-9]* tests, with (0 (tests? )?skipped and )?0 failures'

check() {
    local name=$1
    shift
    local log="$work/$name.log"
    open -nW --stdout "$log" --stderr "$work/$name.err" "$app" --args "$display" "--$name" "$@"
    cat "$log"
    if [[ ! -s "$log" ]] || grep -Eq '^(FAIL|SKIP)' "$log"; then
        echo "Incomplete check: $name" >&2
        exit 1
    fi
}

check ui-test
test "$(grep -c '^PASS ' "$work/ui-test.log")" -eq 43
grep -Fxq 'PASS live slider previews and single undo' "$work/ui-test.log"
check selection-test
test "$(grep -c '^PASS selector ' "$work/selection-test.log")" -eq 5
for selector in area square window legacy cancel; do
    grep -Fxq "PASS selector $selector" "$work/selection-test.log"
done
check editor-test "$work"
editor="$work/editor-live-test.json"
test "$(plutil -extract status raw "$editor")" = PASS
expected='["directory","fixture","window","select","crop","draw","move","nudge","undo","redo","arrow","render","png","resize","rotate","merge","rasterize","gesture-switch","cancel-and-branch"]'
actual=$(plutil -extract passed json -o - "$editor")
if [[ $actual != "$expected" ]]; then
    echo "Unexpected editor stages: $actual" >&2
    exit 1
fi
test -s "$work/editor-export.png"

# The private XCTest pasteboard cannot negotiate a real drag destination.
# Require a native session and verify the received PNG before accepting the build.
for review in drag experience; do
    Scripts/review-native.sh "$review" "$display" --skip-build | tee "$work/$review.log"
done
grep -Fq 'PASS AppKit drag delivered one PNG' "$work/drag.log"
grep -Fxq 'PASS experience' "$work/experience.log"

if [[ ${1:-} == --live ]]; then
    check access-status
    check live-test
    for stage in window region scroll up manual; do
        grep -q "^PASS $stage " "$work/live-test.log"
    done
fi
