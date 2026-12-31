#!/bin/bash
set -euo pipefail

if command -v cargo >/dev/null; then
    cargo_bin="$(command -v cargo)"
else
    cargo_bin="$HOME/.cargo/bin/cargo"
fi

if [[ ! -x "$cargo_bin" ]]; then
    echo "error: Install Rust with cargo and the aarch64-apple-darwin target." >&2
    exit 1
fi

"$cargo_bin" build --release --locked --offline --features c-api \
    --manifest-path "$PROJECT_DIR/Vendor/TinyASR/Cargo.toml" \
    --target aarch64-apple-darwin --target-dir "$TARGET_TEMP_DIR/tinyasr"
