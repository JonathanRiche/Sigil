#!/usr/bin/env bash
# Builds the Rust session core as a static library for iOS (run on the Mac, from the repo root
# or the synced scratch copy). Usage: ios/scripts/build-rust.sh [device|simulator|both]
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$root"
export PATH="$HOME/.local/share/mise/shims:$HOME/.cargo/bin:$PATH"
# Keep downloaded crates and build output inside this checkout so they can be removed with it.
export CARGO_HOME="${CARGO_HOME:-$root/.cargo-home}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/target}"
export IPHONEOS_DEPLOYMENT_TARGET=16.0
which=${1:-device}
targets=()
case "$which" in
  device) targets=(aarch64-apple-ios) ;;
  simulator) targets=(aarch64-apple-ios-sim) ;;
  both) targets=(aarch64-apple-ios aarch64-apple-ios-sim) ;;
  *) echo "usage: $0 [device|simulator|both]" >&2; exit 2 ;;
esac
out="$root/ios/Native/lib"
for target in "${targets[@]}"; do
  cargo rustc --locked --release --lib --crate-type staticlib --target "$target" -p gliff-android-core
  mkdir -p "$out/$target"
  cp "$CARGO_TARGET_DIR/$target/release/libgliff_android_core.a" "$out/$target/libgliff_android_core.a"
  echo "built $out/$target/libgliff_android_core.a"
done
