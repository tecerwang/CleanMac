#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
CLEANUP_CHECK_DIR=$(mktemp -d /private/tmp/CleanMac-cleanup-build.XXXXXX)
mkdir "$CLEANUP_CHECK_DIR/Release"
CLEANUP_SDK_PATH=$(xcrun --sdk macosx --show-sdk-path)
xcrun swiftc -O -swift-version 5 -default-isolation MainActor -sdk "$CLEANUP_SDK_PATH" \
  -module-cache-path "$CLEANUP_CHECK_DIR/ModuleCache" \
  CleanMac/Models/*.swift CleanMac/Engine/*.swift CleanMac/Support/*.swift \
  CleanMac/ViewModel/ScannerViewModel.swift Tests/CleanupChecks.swift \
  -o "$CLEANUP_CHECK_DIR/Release/CleanupChecks"
"$CLEANUP_CHECK_DIR/Release/CleanupChecks"
