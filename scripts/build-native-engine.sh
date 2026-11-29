#!/usr/bin/env bash
# Builds the native engine for a physical iPhone or iPad: melee-pc's embedded
# melee_engine library (ref/melee-pc, src/pc/engine.h), compiled from the
# completed decompilation. The result is game code, like the translated
# module, so it stays private: scripts/stage-ios-modules.py adds it to a local
# app and the public packager refuses it.
#
# Requires Xcode's iOS SDK, CMake, Ninja, Homebrew GCC (`brew install gcc`;
# the decompilation needs GCC's scalar_storage_order) and Rust 1.88.0 with the
# aarch64-apple-ios target. Downloads its pinned third-party sources.
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
SOURCE="$ROOT/ref/melee-pc"
BUILD="$SOURCE/build/ios-meleepad"
OUTPUT="$BUILD/NativeEngine"

[[ -f "$SOURCE/src/pc/engine.h" ]] || {
  echo "ref/melee-pc is missing; run scripts/bootstrap-dependencies.sh" >&2
  exit 1
}
gcc_found=""
for version in 20 19 18 17 16 15 14 13; do
  if command -v "gcc-$version" >/dev/null; then
    gcc_found="gcc-$version"
    break
  fi
done
[[ -n "$gcc_found" ]] || { echo "Homebrew GCC is required: brew install gcc" >&2; exit 1; }

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
export IOS_SDK_PATH="$SDK"
export IPHONEOS_DEPLOYMENT_TARGET=16.0
export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.88.0}"
export PATH="$HOME/.cargo/bin:$PATH"
# Only pinned sources built for iOS: never Homebrew's macOS libraries.
export PKG_CONFIG_LIBDIR=/var/empty
export PKG_CONFIG_PATH=

cmake -S "$SOURCE" -B "$BUILD" -G Ninja \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT="$SDK" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" \
  -DCMAKE_C_COMPILER=/usr/bin/clang \
  -DCMAKE_CXX_COMPILER=/usr/bin/clang++ \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_DISABLE_FIND_PACKAGE_PkgConfig=ON \
  -DRust_CARGO_TARGET=aarch64-apple-ios \
  -DMELEE_ENGINE_LIBRARY=ON \
  -DAURORA_ENABLE_GX=ON -DAURORA_ENABLE_DVD=ON -DAURORA_ENABLE_CARD=ON \
  -DAURORA_ENABLE_THP=ON -DAURORA_ENABLE_RMLUI=ON -DAURORA_CACHE_USE_ZSTD=OFF \
  -DAURORA_DAWN_PROVIDER=package -DAURORA_SDL3_PROVIDER=vendor \
  -DAURORA_SDL3_LINKAGE=static -DAURORA_NOD_PROVIDER=vendor \
  -DBUILD_SHARED_LIBS=OFF -DPNG_SHARED=OFF -DPNG_STATIC=ON -DPNG_FRAMEWORK=OFF \
  -DCOMPILER_SUPPORTS_FOBJC_ARC=ON \
  -DSDL_VIDEO=OFF -DSDL_JOYSTICK=OFF -DSDL_HAPTIC=OFF -DSDL_SENSOR=OFF \
  -DSDL_CAMERA=OFF -DSDL_DIALOG=OFF -DSDL_TRAY=OFF -DSDL_GPU=OFF -DSDL_HIDAPI=OFF
ninja -C "$BUILD" melee_engine

mkdir -p "$OUTPUT"
cp "$BUILD/libmelee_engine.dylib" "$OUTPUT/gGALE01r2_native.dylib"
gzip -dc "$SOURCE/tools/initial_pipeline_cache.db.gz" > "$OUTPUT/initial_pipeline_cache.db"
echo "Native engine: $OUTPUT/gGALE01r2_native.dylib"
