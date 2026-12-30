#!/usr/bin/env bash
# Build the Rust core for iPhone and iPad and generate its Swift side into
# ios/Generated. Run on a Mac before opening the Xcode project, and again
# after a change under core/. `--device` skips the simulator.
set -euo pipefail
cd "$(dirname "$0")/.."

export IPHONEOS_DEPLOYMENT_TARGET=17.0
out=ios/Generated
targets=(aarch64-apple-ios)
[ "${1:-}" = "--device" ] || targets+=(aarch64-apple-ios-sim)

cargo build --release --lib "${targets[@]/#/--target=}"

rm -rf "$out"
mkdir -p "$out/headers"
cargo run --quiet --features bindgen --bin uniffi-bindgen -- generate \
    --library "target/${targets[0]}/release/libmgliff_core.a" \
    --language swift --out-dir "$out"
mv "$out"/*.h "$out/headers/"
mv "$out"/*.modulemap "$out/headers/module.modulemap"

args=()
for target in "${targets[@]}"; do
    args+=(-library "target/$target/release/libmgliff_core.a" -headers "$out/headers")
done
xcodebuild -create-xcframework "${args[@]}" -output "$out/MgliffCore.xcframework" >/dev/null
rm -rf "$out/headers"
echo "ios/Generated is ready"
