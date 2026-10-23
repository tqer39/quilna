#!/bin/sh
set -eu

# Optional WindowServer smoke test, separate from the portable Swift unit tests.
task_script_directory=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
task_apple_directory=$(CDPATH='' cd -- "$task_script_directory/.." && pwd)
task_root=$(CDPATH='' cd -- "$task_apple_directory/.." && pwd)
[ "$(uname -s)" = Darwin ] || { echo 'This check requires a graphical macOS session.' >&2; exit 78; }
[ "$#" -le 1 ] || { echo 'usage: test-macos-startup.sh [new-result-directory]' >&2; exit 2; }
if pgrep -x StartupUIProbe >/dev/null 2>&1; then
  echo 'A startup probe is already running; stop that diagnostic before another run.' >&2
  exit 78
fi
if [ "$#" = 1 ]; then
  mkdir "$1"
  task_result=$(CDPATH='' cd -- "$1" && pwd)
else
  mkdir -p "$task_root/.local-state"
  task_result=$(mktemp -d "$task_root/.local-state/startup-ui.XXXXXX")
fi
task_pid=
cleanup() {
  if [ -n "$task_pid" ]; then kill "$task_pid" 2>/dev/null || :; wait "$task_pid" 2>/dev/null || :; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
fail() { printf 'FAIL: startup UI: %s; evidence: %s\n' "$1" "$task_result" >&2; exit 1; }

# The source override supports a preserved negative control; it never edits it.
export TSUMIKI_STARTUP_UI_SOURCE="${TSUMIKI_STARTUP_UI_PACKAGE:-$task_apple_directory}"
mkdir -p "$task_result/host/Sources/StartupUIProbe" "$task_result/host/Sources/SeedStartupUIFixture"
cp "$task_apple_directory/Diagnostics/StartupUIProbe.swift" "$task_result/host/Sources/StartupUIProbe/"
cp "$task_apple_directory/Diagnostics/SeedStartupUIFixture.swift" "$task_result/host/Sources/SeedStartupUIFixture/"
cat > "$task_result/host/Package.swift" <<'MANIFEST'
// swift-tools-version: 6.0
import Foundation
import PackageDescription
let package = Package(name: "StartupUIRegression", platforms: [.macOS(.v14)],
    dependencies: [.package(name: "TextbookSource", path: ProcessInfo.processInfo.environment["TSUMIKI_STARTUP_UI_SOURCE"]!)],
    targets: [
        .executableTarget(name: "StartupUIProbe", dependencies: [.product(name: "TextbookCore", package: "TextbookSource"), .product(name: "TextbookUI", package: "TextbookSource")]),
        .executableTarget(name: "SeedStartupUIFixture", dependencies: [.product(name: "TextbookCore", package: "TextbookSource")])
    ], swiftLanguageModes: [.v6])
MANIFEST
swift --version > "$task_result/environment.txt" 2>&1
sw_vers >> "$task_result/environment.txt"
shasum -a 256 "$TSUMIKI_STARTUP_UI_SOURCE"/Sources/TextbookUI/*.swift \
  "$TSUMIKI_STARTUP_UI_SOURCE"/Sources/TextbookCore/*.swift \
  "$task_result"/host/Sources/*/*.swift > "$task_result/source-sha256.txt"
swift build --package-path "$task_result/host" --scratch-path "$task_result/build" \
  -c release -Xswiftc -enable-testing > "$task_result/build.log" 2>&1 || fail 'probe build failed'
task_binary_directory=$(swift build --package-path "$task_result/host" --scratch-path "$task_result/build" -c release --show-bin-path)
"$task_binary_directory/SeedStartupUIFixture" seed "$task_result/library" > "$task_result/fixture-before.json"
grep -F '"cachedRows":"4000"' "$task_result/fixture-before.json" >/dev/null || fail 'fixture does not contain 4000 cached rows'
task_bundle="$task_result/StartupUIProbe.app"
mkdir -p "$task_bundle/Contents/MacOS"
cp "$task_binary_directory/StartupUIProbe" "$task_bundle/Contents/MacOS/"
cat > "$task_bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>StartupUIProbe</string>
<key>CFBundleIdentifier</key><string>work.tqer39.tsumikitext.qa.startup-regression</string>
<key>CFBundleName</key><string>Target mac14-swift6</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$task_bundle" > "$task_result/sign.log" 2>&1
shasum -a 256 "$task_bundle/Contents/MacOS/StartupUIProbe" "$task_bundle/Contents/Info.plist" > "$task_result/bundle-sha256.txt"
pgrep -x StartupUIProbe >/dev/null 2>&1 && fail 'another startup probe began during this build'
"$task_bundle/Contents/MacOS/StartupUIProbe" "$task_result/library" > "$task_result/runtime.log" 2>&1 &
task_pid=$!
task_attempt=0
until grep -F 'startup-ui: cachedRows=4000' "$task_result/runtime.log" >/dev/null; do
  kill -0 "$task_pid" 2>/dev/null || fail 'probe exited before cache materialization'
  task_attempt=$((task_attempt + 1))
  [ "$task_attempt" -lt 150 ] || fail 'cache materialization marker was not observed'
  sleep 0.1
done
grep -F 'startup-ui: window-created' "$task_result/runtime.log" >/dev/null || fail 'diagnostic window was not created'
# Observe layout after the model is populated, without filtering the raw log.
sleep 5
kill -0 "$task_pid" 2>/dev/null || fail 'probe exited during layout observation'
kill "$task_pid"
wait "$task_pid" 2>/dev/null || :
task_pid=
"$task_binary_directory/SeedStartupUIFixture" inspect "$task_result/library" > "$task_result/fixture-after.json"
cmp -s "$task_result/fixture-before.json" "$task_result/fixture-after.json" || fail 'saved fixture values changed'
if grep -F 'reentrant operation' "$task_result/runtime.log" >/dev/null; then fail 'AppKit row-height reentrancy'; fi
printf 'PASS: 4000-row startup warning smoke; evidence: %s\n' "$task_result"
