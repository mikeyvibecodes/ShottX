#!/bin/bash
# Link the chosen walkthrough against the testable application without installing
# a new app, registering shortcuts, or changing the signed release's permissions.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
case ${1:-} in
    windows) harness=WindowReview; suite=WindowChromeTests ;;
    hotkeys) harness=ReviewHotkeys; suite=MenuShortcutTests ;;
    library) harness=ReviewLibrary; suite=LibraryStateTests ;;
    journeys) harness=ReviewJourneys; suite=ApplicationRoutingTests ;;
    experience) harness=ReviewExperience; suite=WindowChromeTests ;;
    drag) harness=ReviewDrag; suite=FilePromiseTests ;;
    save) harness=ReviewSave; suite=ExportTests ;;
    *) echo "Usage: Scripts/review-native.sh windows|hotkeys|library|journeys|experience|drag|save [--external] [--skip-build]" >&2; exit 2 ;;
esac
shift
display=--built-in
case ${1:-} in --built-in|--external) display=$1; shift ;; esac
if [[ $# -gt 1 || ( $# == 1 && $1 != --skip-build ) ]]; then exit 2; fi
# Avoid presenting test windows on an unattended, locked desktop.
xcrun swift -e 'import CoreGraphics
if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
    session["CGSSessionScreenIsLocked"] as? Bool == true {
    print("SKIP Native checks require an unlocked desktop")
    exit(2)
}'

scratch=${SHOTTX_TEST_DIR:-.build/tests}
mkdir -p .build/verification
out=$(mktemp -d "$PWD/.build/verification/$harness.XXXXXXXX")
echo "Review directory $out"
if [[ ${1:-} != --skip-build ]]; then
    xcrun swift test --scratch-path "$scratch" -j 6 --filter "$suite" > "$out/build.log" 2>&1 || {
        tail -25 "$out/build.log"; exit 1
    }
fi
objects=("$scratch"/out/Intermediates.noindex/Shottx.build/Debug/*testable*/Objects-normal/"$(uname -m)")
[[ ${#objects[@]} -eq 1 && -d ${objects[0]} ]] || { echo "Expected one Xcode testable object directory" >&2; exit 1; }
xcrun swiftc -parse-as-library -I "$scratch/debug" "Scripts/$harness.swift" "${objects[0]}"/*.o -o "$out/$harness"
if [[ $harness == WindowReview ]]; then
    for style in light dark; do
        "$out/$harness" "$out/$style" "$style" "$display" --ui-test | tee "$out/$style.log"
    done
else
    "$out/$harness" "$display" --ui-test | tee "$out/result.log"
fi
