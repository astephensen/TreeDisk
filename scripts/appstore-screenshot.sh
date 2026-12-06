#!/bin/sh
# Makes the App Store screenshot: the app showing its demo data, on a gradient backdrop.
# Usage: scripts/appstore-screenshot.sh [output.png]     (default: appstore/screenshot-1.png)
#
# It builds a Debug copy, launches it with --demo, and has the app capture its own window,
# so it needs no Screen Recording permission. The app window appears briefly while it runs.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
case "${1:-}" in
  "") output="$root/appstore/screenshot-1.png" ;;
  /*) output=$1 ;;
  *) output="$PWD/$1" ;;
esac
work="${TMPDIR:-/tmp}/treedisk-screenshot"
window="$work/window.png"
mkdir -p "$work"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

echo "Building…"
xcodebuild -project "$root/TreeDisk.xcodeproj" -scheme TreeDisk -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$work/build" CODE_SIGNING_ALLOWED=NO \
  build > "$work.log" 2>&1 || { tail -30 "$work.log"; echo "Build failed. Full log: $work.log"; exit 1; }

# 1240×775 points is 2480×1550 pixels on a Retina display, which leaves a margin in 2880×1800.
echo "Capturing…"
rm -f "$window"
open -n "$work/build/Build/Products/Debug/TreeDisk.app" --args --demo "--screenshot=$window" --size 1240x775
tries=0
while [ ! -s "$window" ]; do
  tries=$((tries + 1))
  [ "$tries" -le 20 ] || { echo "The app did not save a screenshot."; exit 1; }
  sleep 1
done
sleep 1

mkdir -p "$(dirname "$output")"
swift "$root/scripts/compose-screenshot.swift" "$window" "$output"
echo "Saved $output"
sips -g pixelWidth -g pixelHeight -g hasAlpha "$output" | tail -3
