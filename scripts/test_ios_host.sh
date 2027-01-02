#!/bin/sh
set -eu
export TMPDIR="${CODEX_VERIFY_DIR:?use the common verification runner}"
cd "$(dirname "$0")/.."
out="$CODEX_VERIFY_DIR/Probe.swift"
echo 'import Foundation
import CryptoKit
import Security' > "$out"
sed -n '/^private enum NoteBridge/,$p' ios/Runner/SceneDelegate.swift >> "$out"
xcrun -sdk iphoneos swiftc -typecheck -target arm64-apple-ios15.0 "$out"
cat scripts/test_ios_host.swift >> "$out"
xcrun swift "$out"
