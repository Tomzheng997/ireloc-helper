#!/bin/bash
# Builds the Rust FFI core (RustCore/, crate ireloc_dvt_ffi) as an iOS
# device staticlib and copies it to build/rust/libireloc_dvt_ffi.a, where
# project.yml's LIBRARY_SEARCH_PATHS points. Run before `xcodegen generate`
# / xcodebuild. Idempotent: safe to re-run (cargo and rustup no-op when
# everything is already in place).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
# Match project.yml's deployment target, or the C parts (ring) are built for
# the SDK's iOS version and may not load on older devices. (AltLoad lesson.)
export IPHONEOS_DEPLOYMENT_TARGET=16.0

# Pick up a rustup-managed toolchain that isn't on PATH yet (Codemagic runs
# each script step in a fresh shell, so ~/.cargo/bin may be missing).
if [ -f "$HOME/.cargo/env" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.cargo/env"
fi

# Install rustup if there is no cargo at all (fresh Codemagic / local Mac).
# On GitHub Actions the dtolnay/rust-toolchain step already provides cargo,
# so this is skipped there.
if ! command -v cargo >/dev/null 2>&1; then
  echo "==> Installing rustup (minimal profile)"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --profile minimal --default-toolchain stable
  # shellcheck disable=SC1091
  . "$HOME/.cargo/env"
fi

echo "==> Rust toolchain: $(rustc --version) / $(cargo --version)"

# Idempotent: no-ops (after a quick check) if the target is already added.
# Skipped only if cargo exists without rustup (e.g. Homebrew rust), in which
# case the target std must already be present or the build below fails loudly.
if command -v rustup >/dev/null 2>&1; then
  rustup target add aarch64-apple-ios
fi

echo "==> Building Rust staticlib (release, aarch64-apple-ios)"
cargo build --release \
  --target aarch64-apple-ios \
  --manifest-path RustCore/Cargo.toml

SRC="RustCore/target/aarch64-apple-ios/release/libireloc_dvt_ffi.a"
test -f "$SRC"

mkdir -p build/rust
cp "$SRC" build/rust/libireloc_dvt_ffi.a

echo "==> Done:"
ls -lh build/rust/libireloc_dvt_ffi.a
file build/rust/libireloc_dvt_ffi.a
