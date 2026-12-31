#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="${DICTATION_TEST_BUILD_DIR:-$project_dir/.build/self-check}"
resources="${1:-$project_dir/Resources/Models}"
mkdir -p "$build_dir"
PROJECT_DIR="$project_dir" TARGET_TEMP_DIR="$build_dir" "$project_dir/Scripts/build-tinyasr.sh"

xcrun swiftc -O -swift-version 6 -target arm64-apple-macos14.0 \
    -import-objc-header "$project_dir/Sources/TinyASRBridge.h" \
    "$project_dir/Sources/Contracts.swift" "$project_dir/Sources/SessionController.swift" \
    "$project_dir/Sources/MacHoldShortcut.swift" "$project_dir/Sources/MacTextOutput.swift" \
    "$project_dir/Sources/LanguagePacks.swift" "$project_dir/Sources/LanguageTranscriber.swift" \
    "$project_dir/Sources/TinyASRTranscriber.swift" "$project_dir/Tests/SelfCheck.swift" \
    -L "$build_dir/tinyasr/aarch64-apple-darwin/release" -ltinyasr \
    -o "$build_dir/self-check"

arguments=("$resources" "$project_dir/Resources/TinyASRLanguages.json")
if [[ -n "${DICTATION_SPEECH_FIXTURES:-}" ]]; then
    arguments+=("$DICTATION_SPEECH_FIXTURES")
fi
/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$build_dir/self-check" "${arguments[@]}"
