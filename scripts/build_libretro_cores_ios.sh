#!/usr/bin/env bash
set -euo pipefail

# Compiles libretro cores (mGBA + PCSX-ReARMed) from pinned upstream commits
# into isolated iOS arm64 dynamic .framework bundles using @rpath.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/build/Cores/iphoneos}"
WORK_DIR="${2:-$ROOT_DIR/build/CoreSources}"
CACHE_META_FILE="$OUT_DIR/.build-shas"

MGBA_REPO="https://github.com/libretro/mgba.git"
MGBA_SHA="1cf9aba08f86ce07e855cb255bfc254c56e24cd8"

PCSX_REPO="https://github.com/libretro/pcsx_rearmed.git"
PCSX_SHA="921faa093e588c892d702b96419af2196f3d08dc"

EXPECTED_KEY="mgba=${MGBA_SHA};pcsx=${PCSX_SHA};ios=17.0"
CPU_COUNT="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
IOSSDK="$(xcrun --sdk iphoneos --show-sdk-path)"

mkdir -p "$OUT_DIR" "$WORK_DIR"

verify_framework_binary() {
    local name="$1"
    local bin="$OUT_DIR/${name}.framework/${name}"

    if [ ! -f "$bin" ]; then
        echo "ERROR: Missing core framework binary at $bin" >&2
        return 1
    fi

    echo "=== Verifying $name.framework ==="
    local arch_info
    arch_info="$(lipo -info "$bin")"
    echo "  lipo: $arch_info"
    if [[ "$arch_info" != *"arm64"* ]]; then
        echo "ERROR: $bin is not arm64!" >&2
        return 1
    fi

    local deps
    deps="$(otool -L "$bin")"
    echo "$deps" | sed 's/^/  otool: /'
    if echo "$deps" | grep -qE "(/opt/homebrew|/usr/local|/Users/)"; then
        echo "ERROR: $bin links against local host/Homebrew libraries!" >&2
        return 1
    fi
}

write_framework_plist() {
    local name="$1"
    local bundle_id="$2"
    local dest_dir="$3"

    cat > "$dest_dir/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>${name}</string>
	<key>CFBundleIdentifier</key>
	<string>${bundle_id}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${name}</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>17.0</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>iPhoneOS</string>
	</array>
</dict>
</plist>
EOF
}

if [ -f "$CACHE_META_FILE" ] && [ "$(cat "$CACHE_META_FILE")" = "$EXPECTED_KEY" ] \
    && [ -f "$OUT_DIR/CoreMGBA.framework/CoreMGBA" ] \
    && [ -f "$OUT_DIR/CorePCSXReARMed.framework/CorePCSXReARMed" ]; then
    echo "Prebuilt iOS arm64 cores found in cache matching pinned SHAs."
    verify_framework_binary "CoreMGBA"
    verify_framework_binary "CorePCSXReARMed"
    exit 0
fi

# ---------------------------------------------------------------------------
# 1. Build CoreMGBA.framework (libretro/mgba @ $MGBA_SHA)
# ---------------------------------------------------------------------------
echo "=== Building CoreMGBA.framework ($MGBA_SHA) ==="
MGBA_SRC="$WORK_DIR/mgba"
MGBA_BUILD="$WORK_DIR/mgba-build-ios"
rm -rf "$MGBA_SRC" "$MGBA_BUILD"
git clone --filter=blob:none --no-checkout "$MGBA_REPO" "$MGBA_SRC"
git -C "$MGBA_SRC" checkout --detach "$MGBA_SHA"

cmake -S "$MGBA_SRC" -B "$MGBA_BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$IOSSDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
    -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY \
    -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
    -DBUILD_LIBRETRO=ON \
    -DLIBRETRO_STATIC=OFF \
    -DSKIP_LIBRARY=ON \
    -DDISABLE_FRONTENDS=ON \
    -DBUILD_QT=OFF \
    -DBUILD_SDL=OFF \
    -DBUILD_PERF=OFF \
    -DBUILD_TEST=OFF \
    -DBUILD_SUITE=OFF \
    -DM_CORE_GBA=ON \
    -DM_CORE_GB=OFF \
    -DUSE_ZLIB=ON \
    -DUSE_PNG=OFF \
    -DUSE_MINIZIP=OFF \
    -DUSE_LIBZIP=OFF \
    -DUSE_SQLITE3=OFF \
    -DUSE_FFMPEG=OFF \
    -DUSE_LZMA=OFF \
    -DUSE_ELF=OFF \
    -DUSE_EPOXY=OFF \
    -DUSE_DISCORD_RPC=OFF \
    -DUSE_GDB_STUB=OFF \
    -DUSE_EDITLINE=OFF \
    -DUSE_LUA=OFF

cmake --build "$MGBA_BUILD" --target mgba_libretro --parallel "$CPU_COUNT"

MGBA_DYLIB="$(find "$MGBA_BUILD" -maxdepth 3 -name 'mgba_libretro*.dylib' | head -n 1)"
if [ -z "$MGBA_DYLIB" ] || [ ! -f "$MGBA_DYLIB" ]; then
    echo "ERROR: mgba_libretro dylib not produced in $MGBA_BUILD" >&2
    exit 1
fi

rm -rf "$OUT_DIR/CoreMGBA.framework"
mkdir -p "$OUT_DIR/CoreMGBA.framework"
cp "$MGBA_DYLIB" "$OUT_DIR/CoreMGBA.framework/CoreMGBA"
chmod +x "$OUT_DIR/CoreMGBA.framework/CoreMGBA"
strip -x "$OUT_DIR/CoreMGBA.framework/CoreMGBA" || true
install_name_tool -id "@rpath/CoreMGBA.framework/CoreMGBA" "$OUT_DIR/CoreMGBA.framework/CoreMGBA"
write_framework_plist "CoreMGBA" "com.kernelplay.core.mgba" "$OUT_DIR/CoreMGBA.framework"
verify_framework_binary "CoreMGBA"

# ---------------------------------------------------------------------------
# 2. Build CorePCSXReARMed.framework (libretro/pcsx_rearmed @ $PCSX_SHA)
# ---------------------------------------------------------------------------
echo "=== Building CorePCSXReARMed.framework ($PCSX_SHA) ==="
PCSX_SRC="$WORK_DIR/pcsx_rearmed"
rm -rf "$PCSX_SRC"
git clone --filter=blob:none --no-checkout "$PCSX_REPO" "$PCSX_SRC"
git -C "$PCSX_SRC" checkout --detach "$PCSX_SHA"

make -C "$PCSX_SRC" -f Makefile.libretro \
    platform=ios-arm64 \
    IOSSDK="$IOSSDK" \
    MINVERSION="-miphoneos-version-min=17.0" \
    HAVE_CHD=1 \
    USE_LIBRETRO_VFS=1 \
    DYNAREC=0 \
    BUILTIN_GPU=neon \
    -j"$CPU_COUNT"

PCSX_DYLIB="$PCSX_SRC/pcsx_rearmed_libretro_ios.dylib"
if [ ! -f "$PCSX_DYLIB" ]; then
    PCSX_DYLIB="$(find "$PCSX_SRC" -maxdepth 2 -name '*pcsx_rearmed*libretro*.dylib' | head -n 1)"
fi
if [ -z "$PCSX_DYLIB" ] || [ ! -f "$PCSX_DYLIB" ]; then
    echo "ERROR: pcsx_rearmed dylib not produced in $PCSX_SRC" >&2
    exit 1
fi

rm -rf "$OUT_DIR/CorePCSXReARMed.framework"
mkdir -p "$OUT_DIR/CorePCSXReARMed.framework"
cp "$PCSX_DYLIB" "$OUT_DIR/CorePCSXReARMed.framework/CorePCSXReARMed"
chmod +x "$OUT_DIR/CorePCSXReARMed.framework/CorePCSXReARMed"
strip -x "$OUT_DIR/CorePCSXReARMed.framework/CorePCSXReARMed" || true
install_name_tool -id "@rpath/CorePCSXReARMed.framework/CorePCSXReARMed" "$OUT_DIR/CorePCSXReARMed.framework/CorePCSXReARMed"
write_framework_plist "CorePCSXReARMed" "com.kernelplay.core.pcsxrearmed" "$OUT_DIR/CorePCSXReARMed.framework"
verify_framework_binary "CorePCSXReARMed"

echo -n "$EXPECTED_KEY" > "$CACHE_META_FILE"
echo "All libretro iOS arm64 frameworks ready under $OUT_DIR"
