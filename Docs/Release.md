# Build and verify a local release

Use macOS 14 or later and a recent full Xcode installation with its command-line tools. Run from the project root. This build targets the host architecture. The local Apple silicon build is ad hoc signed. The v2 release targets developers building locally from source. The optional local DMG has no Developer ID signature or notarization.

## Build beside the installed copy

To keep a new candidate and tests separate, export the following variables in the same shell as the commands below. Direct inspection commands that name `Shottx.app` and `Shottx.dmg` should run from the output directory.

```sh
export SHOTTX_OUTPUT_DIR="$PWD/.build/package-0.2.3"
export SHOTTX_TEST_DIR="$PWD/.build/next"
Scripts/test.sh
Scripts/build.sh --dmg
Scripts/check-dmg.sh
```

Run the following sequentially on an unlocked desktop using the built-in display. To use a single external monitor instead, add `--external` after the walkthrough name or immediately after `verify.sh`. Use `--skip-build` only after testing the same source in the same scratch directory. The standalone reviews link the testable Swift module. The verification script exercises the packaged executable for interface, selection and editor checks. It then links the testable module for a native drag and a combined editing journey. The in-process drag receiver checks the delivered file name, bytes, colors and transparency. Finder delivery is a separate check.

```sh
Scripts/verify.sh
Scripts/review-native.sh windows --skip-build
Scripts/review-native.sh journeys --skip-build
Scripts/review-native.sh library --skip-build
Scripts/review-native.sh save --skip-build
Scripts/review-native.sh hotkeys --skip-build
```

Save review uses an isolated temporary folder. It cancels Save As and the comparison GIF sheet, checks for unintended files and notifications, then exercises both writers separately. It checks the output type, frame count and colors. It does not simulate a successful native confirmation. A locked session, unexpected window or missing focus invalidates the check. Do not count an attempted panel test as successful without the decoded outputs.

## 1. Establish the source and test baseline

```sh
sw_vers
uname -m
swift --version
Scripts/test.sh
```

The test wrapper selects the installed Xcode developer directory when available. Its scratch path is separate from the release build. Check the XCTest summary, including failures and skips. The trailing Swift Testing summary can report zero tests because the tests use XCTest.

## 2. Package once for the test cycle

```sh
Scripts/build.sh --dmg
codesign --verify --deep --strict --verbose=2 Shottx.app
codesign -dv --verbose=4 Shottx.app
file Shottx.app/Contents/MacOS/Shottx
hdiutil verify Shottx.dmg
shasum -a 256 Shottx.app/Contents/MacOS/Shottx Shottx.dmg
```

The script assembles a fresh bundle, strips the executable, signs it, verifies its signature and creates a compressed disk image when requested. It includes [the installation warning](../Resources/Before%20Installing.txt), the app and an Applications link. The package step replaces the project outputs. It does not install the application. Set `CODE_SIGN_IDENTITY` to a signing identity already configured on the build host if appropriate. The default is ad hoc. The script does not submit anything for notarization.

Use the same bundle location throughout a live run. Rebuilding an ad hoc executable can invalidate macOS grants. Compare the code signature and exact path before diagnosing a permission problem. Avoid resetting working permissions. [Installation](Installation.md) explains the normal permission prompts.

## 3. Verify the installer contents

```sh
Scripts/check-dmg.sh
```

The check mounts the newly built Shottx disk image read-only at a temporary mountpoint, compares its app and warning against the local files, validates the Applications link and detaches its own mount. The supplied reference installer remains untouched.

## 4. Exercise the packaged app

```sh
Scripts/verify.sh
Scripts/verify.sh --live
```

The first command runs automated checks on generated examples. The second includes screen recording and wheel input on the generated window. Run live checks only with consent on the designated display. For the sole external monitor, use `Scripts/verify.sh --external --live`. Keep the fixture visible. A change of focus or obstruction invalidates the affected run. The output folder under `.build/verification` contains hashes, per-stage logs, a JSON editor report, screenshots and the exported example.

For each release, compare the verified hashes with the distributed files. Keep earlier results together with their hashes. A change to source after the build requires a new candidate before that change is covered. Check both the first-run warning and the returning-user path. Never infer successful real uploads, Finder drags, login changes or printing from a callback test.

## 5. Record the decision

Record the version, architecture, exact build hashes, UI results and manual gaps together. Keep separate records for the shipped binary and the testable module. Confirm new user settings, the returning user path and cancellation before sharing a build.

## Package the source

Run `Scripts/package-source.sh` from the project root. The archive includes code, tests, scripts, original icons, the [GPLv3 license](../LICENSE) and user guides. Shottx is licensed under GPL-3.0-only. For each binary release, provide the corresponding source ZIP beside that DMG at no extra charge. Include both hashes and the build number. Never substitute a newer checkout for the matching source. It excludes working builds, disk images, reviewer logs, personal paths, the reference app and reference screenshots. Extract it to an empty directory and run the test and build commands there before publication.
