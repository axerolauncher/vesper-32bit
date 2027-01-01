#!/bin/bash
# Builds Horizon as the shared library Vesper for Android loads (Linux or macOS, with the Android NDK).
#   android/horizon/build.sh   -> android/build/horizon/libvesper_horizon.so
#                                 android/build/prepare-assets/prepare/<abi>/tools.tar.xz (Set up on this phone)
# VESPER_ABI picks the ABI: arm64-v8a (default) or armeabi-v7a (32-bit, Axero Rust).
# Needs rustup's target for that ABI, python3 and the NDK (ANDROID_NDK_HOME, or GitHub's
# ANDROID_NDK_LATEST_HOME). HORIZON_DIR picks the checkout (default android/build/horizon-src); it is
# fetched at HORIZON_SHA when missing.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ANDROID="$(cd "$HERE/.." && pwd)"
ROOT="$(cd "$ANDROID/.." && pwd)"
# The commit Vesper for iOS pins (ios/horizon/build.sh): both phone apps play the same game and take
# the same resources prepared on a PC.
PINNED="$(sed -n 's/^HORIZON_SHA="\${HORIZON_SHA:-\([0-9a-f]\{40\}\)}"$/\1/p' "$ROOT/ios/horizon/build.sh")"
HORIZON_SHA="${HORIZON_SHA:-$PINNED}"
[ -n "$HORIZON_SHA" ] || { echo "No Horizon commit: set HORIZON_SHA"; exit 1; }
SRC="${HORIZON_DIR:-$ANDROID/build/horizon-src}"
OUT="$ANDROID/build/horizon"
PROFILE="${HORIZON_PROFILE:-fast}"
ABI="${VESPER_ABI:-arm64-v8a}"; export VESPER_ABI="$ABI"
case "$ABI" in
  arm64-v8a) TARGET=aarch64-linux-android; LIBCXX_DIR=aarch64-linux-android; CLANG_PREFIX=aarch64-linux-android; ENV_SUFFIX=aarch64_linux_android; CARGO_SUFFIX=AARCH64_LINUX_ANDROID ;;
  armeabi-v7a) TARGET=armv7-linux-androideabi; LIBCXX_DIR=arm-linux-androideabi; CLANG_PREFIX=armv7a-linux-androideabi; ENV_SUFFIX=armv7_linux_androideabi; CARGO_SUFFIX=ARMV7_LINUX_ANDROIDEABI ;;
  *) echo "VESPER_ABI must be arm64-v8a or armeabi-v7a"; exit 1 ;;
esac
API="${ANDROID_API:-26}"

NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_ROOT:-}}}"
[ -d "$NDK" ] || { echo "Set ANDROID_NDK_HOME to the Android NDK"; exit 1; }
case "$(uname -s)" in
  Linux) HOST=linux-x86_64 ;;
  Darwin) HOST=darwin-x86_64 ;;
  *) echo "Build on Linux or macOS"; exit 1 ;;
esac
TC="$NDK/toolchains/llvm/prebuilt/$HOST/bin"
export "CC_$ENV_SUFFIX=$TC/$CLANG_PREFIX$API-clang"
export "CXX_$ENV_SUFFIX=$TC/$CLANG_PREFIX$API-clang++"
export "AR_$ENV_SUFFIX=$TC/llvm-ar"
export "RANLIB_$ENV_SUFFIX=$TC/llvm-ranlib"
CC_VAR="CC_$ENV_SUFFIX"
export "CARGO_TARGET_${CARGO_SUFFIX}_LINKER=${!CC_VAR}"
# 16 KB pages on arm64 (Android 15 devices may use them); every exit goes through the app
# (lib.rs, __wrap_exit); Horizon's own -Zthreads stays.
if [ "$ABI" = arm64-v8a ]; then PAGE="-C link-arg=-Wl,-z,max-page-size=16384"; else PAGE=""; fi
export "CARGO_TARGET_${CARGO_SUFFIX}_RUSTFLAGS=-Zthreads=8 $PAGE -C link-arg=-Wl,--wrap=exit"
export CARGO_INCREMENTAL=0
echo "NDK: $NDK ($(sed -n 's/^Pkg.Revision *= *//p' "$NDK/source.properties" 2>/dev/null)), API $API"

if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$SRC"
  git -C "$SRC" init -q
  git -C "$SRC" remote add origin https://github.com/horizon-rust/horizon.git
fi
if [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$HORIZON_SHA" ]; then
  git -C "$SRC" fetch -q --depth=1 origin "$HORIZON_SHA"
fi
git -C "$SRC" checkout -q --force "$HORIZON_SHA"
git -C "$SRC" clean -q -fdx -e target

cd "$SRC"
# The app tells old game files apart by this version, so it has to be Horizon's.
GAME="$(sed -n 's/^pub const VANILLA_VERSION: &str = "\(.*\)";$/\1/p' crates/horizon-core/src/version.rs)"
grep -qF "MINECRAFT = \"$GAME\"" "$ANDROID/app/src/main/java/xyz/playvesper/android/Game.java" || {
  echo "This Horizon plays Minecraft $GAME: set MINECRAFT in android/app/src/main/java/xyz/playvesper/android/Game.java"; exit 1; }
cargo fetch --target "$TARGET" >/dev/null
WINIT="$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/winit-0.30.13 | head -1)"
# Vesper's name instead of Horizon's, as on desktop and iOS (ios/horizon/rebrand), then Android's changes.
python3 "$ROOT/ios/horizon/rebrand/rebrand.py" "$SRC"
python3 "$HERE/prepare.py" "$WINIT"
python3 "$HERE/prepare_tool.py"

mkdir -p "$OUT"
cargo build -p vesper-horizon-android --lib --profile "$PROFILE" --target "$TARGET" 2>&1 | tee "$OUT/cargo.log"
cp "target/$TARGET/$PROFILE/libvesper_horizon.so" "$OUT/"
# The app ships it without symbols (it is large with them); the copy with them stays for crash reports.
"$TC/llvm-strip" --strip-unneeded -o "$OUT/libvesper_horizon.stripped.so" "$OUT/libvesper_horizon.so"
echo "Horizon library: $(du -h "$OUT/libvesper_horizon.so" | cut -f1), stripped $(du -h "$OUT/libvesper_horizon.stripped.so" | cut -f1)"

# Wasm mods' shared standard library (the game links each wasm mod against it at load), built by Horizon's own
# tool and toolchain pin so it matches the member mods were built for. It goes in the APK's assets; the app copies
# it out and names it in VESPER_WASM_STD (prepare.py). Without it the game still runs, only wasm mods don't load.
WASM_STD="$ANDROID/build/horizon-assets/horizon/horizon-wasm-std.wasm"
rm -rf "$ANDROID/build/horizon-assets"
mkdir -p "$(dirname "$WASM_STD")"
if CARGO_TARGET_DIR="$SRC/target/wasm-std" cargo run --locked -p cargo-horizon-mod -- wasm-std "$WASM_STD" 2>&1 | tee "$OUT/cargo-wasm-std.log"; then
  echo "Wasm standard library: $(du -h "$WASM_STD" | cut -f1)"
else
  echo "::warning::No wasm standard library: wasm mods won't load (see cargo-wasm-std.log)"
  rm -f "$WASM_STD"
fi

# Set up on this phone: horizon-prepare for Android, packed with Java 25 and Horizon's exporter sources into the
# APK's assets (pack_tools.py). Its own target folder: the game's link flags (--wrap=exit) aren't for it, and
# changing them would rebuild the game's cached crates.
PREP_FLAGS="CARGO_TARGET_${CARGO_SUFFIX}_RUSTFLAGS"
env CARGO_TARGET_DIR="$SRC/target/prepare-tool" "$PREP_FLAGS=$PAGE" \
  cargo build -p horizon-prepare --bin horizon-prepare --release --target "$TARGET" 2>&1 | tee "$OUT/cargo-prepare.log"
"$TC/llvm-strip" --strip-unneeded -o "$OUT/horizon-prepare" "$SRC/target/prepare-tool/$TARGET/release/horizon-prepare"
"$TC/llvm-strip" --strip-unneeded -o "$OUT/libc++_shared.so" "$NDK/toolchains/llvm/prebuilt/$HOST/sysroot/usr/lib/$LIBCXX_DIR/libc++_shared.so"
rm -rf "$ANDROID/build/prepare-assets"
python3 "$HERE/pack_tools.py" "$SRC" "$ABI" "$OUT/horizon-prepare" "$OUT/libc++_shared.so" "$ANDROID/build/prepare-assets"
