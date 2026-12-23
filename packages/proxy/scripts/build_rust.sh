#!/bin/bash
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
# TARGET: Ioniq 5 Gen5W_L EU 260128.
# Build the static-musl scourge-proxy binary with the pinned builder toolchain.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
MANIFEST="$REPO/packages/manager/Cargo.toml"
OUT="$ROOT/build/scourge-proxy"

if [ -f "$REPO/config/paths.local.env" ]; then
    # shellcheck disable=SC1091
    . "$REPO/config/paths.local.env"
fi
THIRD_PARTY_DIR="${THIRD_PARTY_DIR:-$REPO/third_party}"
case "$THIRD_PARTY_DIR" in /*) ;; *) THIRD_PARTY_DIR="$REPO/$THIRD_PARTY_DIR" ;; esac
RUST_TOOLCHAIN_DIR="${RUST_TOOLCHAIN_DIR:-$THIRD_PARTY_DIR/rust/toolchain}"
case "$RUST_TOOLCHAIN_DIR" in /*) ;; *) RUST_TOOLCHAIN_DIR="$REPO/$RUST_TOOLCHAIN_DIR" ;; esac
BUILD="${PROXY_BUILD_DIR:-$THIRD_PARTY_DIR/rust/build/scourge-proxy}"
VENDOR="${PROXY_VENDOR_DIR:-$THIRD_PARTY_DIR/rust/vendor/scourge-manager}"
TARGET=x86_64-unknown-linux-musl
CARGO="$RUST_TOOLCHAIN_DIR/bin/cargo"
RUSTC="$RUST_TOOLCHAIN_DIR/bin/rustc"
RUST_LLD="$RUST_TOOLCHAIN_DIR/lib/rustlib/x86_64-unknown-linux-gnu/bin/rust-lld"

[ -x "$CARGO" ] && [ -x "$RUSTC" ] && [ -x "$RUST_LLD" ] || {
    echo "ERROR: pinned Rust toolchain not found at $RUST_TOOLCHAIN_DIR" >&2
    exit 1
}
[ -d "$VENDOR" ] || {
    echo "ERROR: vendored manager crates not found at $VENDOR" >&2
    echo "  Run: sh packages/manager/scripts/build.sh --fetch" >&2
    exit 1
}
command -v readelf >/dev/null 2>&1 || {
    echo "ERROR: readelf is required to verify the static binary" >&2
    exit 1
}
toml_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}
mkdir -p "$BUILD/cargo-home" "$ROOT/build"
cat > "$BUILD/cargo-home/config.toml" <<EOF
[build]
target = "$(toml_escape "$TARGET")"

[target.$(toml_escape "$TARGET")]
linker = "$(toml_escape "$RUST_LLD")"

[source.crates-io]
replace-with = "vendored-sources"

[source.vendored-sources]
directory = "$(toml_escape "$VENDOR")"
EOF
CARGO_HOME="$BUILD/cargo-home" CARGO_TARGET_DIR="$BUILD/target" RUSTC="$RUSTC" \
    "$CARGO" build --release --locked --offline --target "$TARGET" \
        --manifest-path "$MANIFEST" -p scourge-proxy
BIN="$BUILD/target/$TARGET/release/scourge-proxy"
[ -f "$BIN" ] || { echo "ERROR: cargo did not produce $BIN" >&2; exit 1; }
if readelf -l "$BIN" 2>/dev/null | grep -q INTERP; then
    echo "ERROR: binary has a program interpreter" >&2
    exit 1
fi
if readelf -d "$BIN" 2>/dev/null | grep -q NEEDED; then
    echo "ERROR: binary has dynamic dependencies" >&2
    exit 1
fi
cp -f "$BIN" "$OUT"
chmod 0755 "$OUT"
echo "wrote $OUT ($(stat -c '%s' "$OUT") bytes)"
echo "sha256 $(sha256sum "$OUT" | cut -d' ' -f1)"
