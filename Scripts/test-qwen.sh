#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
gguf="${1:?Usage: Scripts/test-qwen.sh MODEL.gguf [runtime-framework-directory]}"
build_dir="${DICTATION_TEST_BUILD_DIR:-$project_dir/.build/qwen-check}"
frameworks="$project_dir/Vendor/Llama"
static="$frameworks/Static"
runtime=(-I "$static" "$static/libllama.a" -lc++ -framework Accelerate -framework Metal)
if [[ -n "${2:-}" ]]; then
    runtime=(-F "$frameworks" -framework llama -Xlinker -rpath -Xlinker "$2")
fi
mkdir -p "$build_dir"

xcrun swiftc -O -swift-version 6 -target arm64-apple-macos14.0 \
    "${runtime[@]}" \
    "$project_dir/Sources/Contracts.swift" "$project_dir/Sources/QwenRewriter.swift" \
    "$project_dir/Tests/ModelCleanupCheck.swift" -o "$build_dir/qwen-check"

/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$build_dir/qwen-check" "$gguf"
