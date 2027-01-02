#!/bin/sh
set -eu
work=$(mktemp -d "${COMMON_APP_BUILD:?use the common verification runner}/ios-host.XXXXXXXX")
tmp=$(mktemp -d /private/tmp/tn-check.XXXXXXXX)
ln -s "$work" "$tmp/work"
trap 'unlink "$tmp/work"; rmdir "$tmp"' EXIT
export TMPDIR="$tmp/work/"
cd "$(dirname "$0")/.."
out="$work/Probe.swift"
echo 'import Foundation
import CryptoKit
import Network
import Security' > "$out"
sed -n '/^private enum NoteBridge/,$p' ios/Runner/SceneDelegate.swift >> "$out"
xcrun -sdk iphoneos swiftc -typecheck -target arm64-apple-ios15.0 "$out"
cat scripts/test_ios_host.swift >> "$out"
xcrun swift "$out"
