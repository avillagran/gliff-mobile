#!/usr/bin/env bash
# Build the Rust core for Android and generate its Kotlin side into the app.
# Run before the Gradle build, and again after a change under core/. Needs
# ANDROID_NDK_HOME and the Rust targets named below.
set -euo pipefail
cd "$(dirname "$0")/.."

api=29
app=android/app/src/main
tools=("${ANDROID_NDK_HOME:?set it to the NDK}"/toolchains/llvm/prebuilt/*/bin)
target_dir=${CARGO_TARGET_DIR:-target}
targets=(aarch64-linux-android:arm64-v8a x86_64-linux-android:x86_64)

args=()
for pair in "${targets[@]}"; do
    target=${pair%%:*}
    name=${target//-/_}
    clang=${tools[0]}/$target$api-clang
    export "CC_$name=$clang" "AR_$name=${tools[0]}/llvm-ar"
    export "CARGO_TARGET_${name^^}_LINKER=$clang"
    # Devices with 16 KB pages refuse libraries aligned to less.
    export "CARGO_TARGET_${name^^}_RUSTFLAGS=-C link-arg=-Wl,-z,max-page-size=16384"
    args+=(--target "$target")
done
cargo build --release --lib "${args[@]}"

for pair in "${targets[@]}"; do
    mkdir -p "$app/jniLibs/${pair##*:}"
    cp "$target_dir/${pair%%:*}/release/libmgliff_core.so" "$app/jniLibs/${pair##*:}/"
done
rm -rf "$app/java/uniffi"
cargo run --quiet --features bindgen --bin uniffi-bindgen -- generate \
    --library "$target_dir/aarch64-linux-android/release/libmgliff_core.so" \
    --language kotlin --no-format --out-dir "$app/java"
echo "The Android core is ready"
