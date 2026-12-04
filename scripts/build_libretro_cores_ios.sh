#!/usr/bin/env bash
set -euo pipefail

# Compiles the libretro cores (mGBA, PCSX-ReARMed, Snes9x, melonDS DS, Genesis Plus GX,
# Mupen64Plus-Next, SwanStation) from pinned upstream commits into isolated iOS arm64
# dynamic .framework bundles. Only one core is dlopen'd at a time at runtime.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/build/Cores/iphoneos}"
WORK_DIR="${2:-$ROOT_DIR/build/CoreSources}"

MGBA_REPO="https://github.com/libretro/mgba.git"
MGBA_SHA="1cf9aba08f86ce07e855cb255bfc254c56e24cd8"

PCSX_REPO="https://github.com/libretro/pcsx_rearmed.git"
PCSX_SHA="921faa093e588c892d702b96419af2196f3d08dc"

SNES9X_REPO="https://github.com/libretro/snes9x.git"
SNES9X_SHA="204ea1c0b851f960cbf223075eb1c25641cb483c"

# melonDS DS (JesseTG) v1.4.0: the maintained libretro port, replaces the legacy libretro/melonDS
# fork. Packaged under the same CoreMelonDS.framework name.
MELONDS_REPO="https://github.com/JesseTG/melonds-ds.git"
MELONDS_SHA="f394adbacb5722ee97c1b37c8064da9a25818310"

GPGX_REPO="https://github.com/libretro/Genesis-Plus-GX.git"
GPGX_SHA="51348f65738b0c75f4b8b4488fbc67645e3769af"

MUPEN_REPO="https://github.com/libretro/mupen64plus-libretro-nx.git"
MUPEN_SHA="8623e490a8773fcb6c10f424cebbdb0ac44e88ea"

SWAN_REPO="https://github.com/libretro/swanstation.git"
SWAN_SHA="631f0fb31b809e0f889d7c551fe695788e39c1d3"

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

    echo "=== Verifying ${name}.framework ==="
    local arch_info
    arch_info="$(lipo -info "$bin")"
    echo "  lipo: $arch_info"
    if [[ "$arch_info" != *"arm64"* ]]; then
        echo "ERROR: $bin is not arm64!" >&2
        return 1
    fi

    local deps
    deps="$(otool -L "$bin" | tail -n +2)"  # line 1 is the binary path itself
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

package_framework() {
    local name="$1"
    local bundle_id="$2"
    local dylib_path="$3"
    local sha="$4"

    local fw_dir="$OUT_DIR/${name}.framework"
    rm -rf "$fw_dir"
    mkdir -p "$fw_dir"
    cp "$dylib_path" "$fw_dir/$name"
    chmod +x "$fw_dir/$name"
    strip -x "$fw_dir/$name" || true
    install_name_tool -id "@rpath/${name}.framework/${name}" "$fw_dir/$name"
    write_framework_plist "$name" "$bundle_id" "$fw_dir"
    echo -n "${sha}:ios=17.0" > "$fw_dir/.kernel-core-sha"
    verify_framework_binary "$name"
}

is_core_cached() {
    local name="$1"
    local sha="$2"
    local fw_dir="$OUT_DIR/${name}.framework"
    if [ -f "$fw_dir/.kernel-core-sha" ] \
        && [ "$(cat "$fw_dir/.kernel-core-sha")" = "${sha}:ios=17.0" ] \
        && [ -f "$fw_dir/$name" ]; then
        return 0
    fi
    return 1
}

clone_pinned() {
    local repo="$1"
    local sha="$2"
    local dest="$3"
    rm -rf "$dest"
    git clone --filter=blob:none --no-checkout "$repo" "$dest"
    git -C "$dest" checkout --detach "$sha"
}

# ---------------------------------------------------------------------------
# 1. CoreMGBA.framework
# ---------------------------------------------------------------------------
build_mgba() {
if is_core_cached "CoreMGBA" "$MGBA_SHA"; then
    echo "Cache hit: CoreMGBA.framework ($MGBA_SHA)"
    verify_framework_binary "CoreMGBA"
else
    echo "=== Building CoreMGBA.framework ($MGBA_SHA) ==="
    MGBA_SRC="$WORK_DIR/mgba"
    MGBA_BUILD="$WORK_DIR/mgba-build-ios"
    rm -rf "$MGBA_BUILD"
    clone_pinned "$MGBA_REPO" "$MGBA_SHA" "$MGBA_SRC"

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
        -DM_CORE_GB=ON \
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
    package_framework "CoreMGBA" "com.kernelplay.core.mgba" "$MGBA_DYLIB" "$MGBA_SHA"
fi
}

# ---------------------------------------------------------------------------
# 2. CorePCSXReARMed.framework (No JIT: DYNAREC=0 + NEON)
# ---------------------------------------------------------------------------
build_pcsx() {
if is_core_cached "CorePCSXReARMed" "$PCSX_SHA"; then
    echo "Cache hit: CorePCSXReARMed.framework ($PCSX_SHA)"
    verify_framework_binary "CorePCSXReARMed"
else
    echo "=== Building CorePCSXReARMed.framework ($PCSX_SHA) ==="
    PCSX_SRC="$WORK_DIR/pcsx_rearmed"
    clone_pinned "$PCSX_REPO" "$PCSX_SHA" "$PCSX_SRC"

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
    package_framework "CorePCSXReARMed" "com.kernelplay.core.pcsxrearmed" "$PCSX_DYLIB" "$PCSX_SHA"
fi
}

# ---------------------------------------------------------------------------
# 3. CoreSnes9x.framework (SNES .sfc / .smc)
# ---------------------------------------------------------------------------
build_snes9x() {
if is_core_cached "CoreSnes9x" "$SNES9X_SHA"; then
    echo "Cache hit: CoreSnes9x.framework ($SNES9X_SHA)"
    verify_framework_binary "CoreSnes9x"
else
    echo "=== Building CoreSnes9x.framework ($SNES9X_SHA) ==="
    SNES_SRC="$WORK_DIR/snes9x"
    clone_pinned "$SNES9X_REPO" "$SNES9X_SHA" "$SNES_SRC"

    make -C "$SNES_SRC/libretro" \
        platform=ios-arm64 \
        IOSSDK="$IOSSDK" \
        MINVERSION="-miphoneos-version-min=17.0" \
        -j"$CPU_COUNT"

    SNES_DYLIB="$SNES_SRC/libretro/snes9x_libretro_ios.dylib"
    if [ ! -f "$SNES_DYLIB" ]; then
        SNES_DYLIB="$(find "$SNES_SRC/libretro" -maxdepth 2 -name '*snes9x*libretro*.dylib' | head -n 1)"
    fi
    package_framework "CoreSnes9x" "com.kernelplay.core.snes9x" "$SNES_DYLIB" "$SNES9X_SHA"
fi
}

# ---------------------------------------------------------------------------
# 4. CoreMelonDS.framework (melonDS DS: NDS/DSi, interpreter, software renderer)
# ---------------------------------------------------------------------------
build_melonds() {
if is_core_cached "CoreMelonDS" "$MELONDS_SHA"; then
    echo "Cache hit: CoreMelonDS.framework ($MELONDS_SHA)"
    verify_framework_binary "CoreMelonDS"
else
    echo "=== Building CoreMelonDS.framework (melonDS DS $MELONDS_SHA) ==="
    MDS_SRC="$WORK_DIR/melonds-ds"
    MDS_BUILD="$WORK_DIR/melonds-ds-build-ios"
    rm -rf "$MDS_BUILD"
    clone_pinned "$MELONDS_REPO" "$MELONDS_SHA" "$MDS_SRC"
    # WORK_DIR is relative and cmake runs from inside the source tree: resolve it first.
    mkdir -p "$MDS_BUILD"
    MDS_BUILD="$(cd "$MDS_BUILD" && pwd)"

    # Same arguments as upstream's libretro iOS CI job (FetchContent pulls melonDS itself).
    (
        cd "$MDS_SRC"
        CXXFLAGS="-Wno-deprecated-declarations -Wno-unknown-attributes"         cmake -S . -B "$MDS_BUILD"             --toolchain ./cmake/toolchain/ios.toolchain.cmake             -DPLATFORM=OS64             -DDEPLOYMENT_TARGET=17.0             -DBUILD_AS_SHARED_LIBRARY=ON             -DCMAKE_BUILD_TYPE=Release             -Wno-deprecated
    )
    cmake --build "$MDS_BUILD" --target melondsds_libretro --config Release --parallel "$CPU_COUNT"

    MDS_DYLIB="$(find "$MDS_BUILD" -name 'melondsds_libretro*.dylib' | head -n 1)"
    package_framework "CoreMelonDS" "com.kernelplay.core.melondsds" "$MDS_DYLIB" "$MELONDS_SHA"
fi
}

# ---------------------------------------------------------------------------
# 5. CoreGenesisPlusGX.framework (Mega Drive / Genesis, Master System, Game Gear, Sega CD)
# ---------------------------------------------------------------------------
build_gpgx() {
if is_core_cached "CoreGenesisPlusGX" "$GPGX_SHA"; then
    echo "Cache hit: CoreGenesisPlusGX.framework ($GPGX_SHA)"
    verify_framework_binary "CoreGenesisPlusGX"
else
    echo "=== Building CoreGenesisPlusGX.framework ($GPGX_SHA) ==="
    GPGX_SRC="$WORK_DIR/genesis_plus_gx"
    clone_pinned "$GPGX_REPO" "$GPGX_SHA" "$GPGX_SRC"

    make -C "$GPGX_SRC" -f Makefile.libretro         platform=ios-arm64         IOSSDK="$IOSSDK"         MINVERSION="-miphoneos-version-min=17.0"         -j"$CPU_COUNT"

    GPGX_DYLIB="$(find "$GPGX_SRC" -maxdepth 1 -name 'genesis_plus_gx*libretro*.dylib' | head -n 1)"
    package_framework "CoreGenesisPlusGX" "com.kernelplay.core.genesisplusgx" "$GPGX_DYLIB" "$GPGX_SHA"
fi
}

# ---------------------------------------------------------------------------
# 6. CoreMupen64PlusNext.framework (N64: cached interpreter, ParaLLEl-RDP over Vulkan)
# ---------------------------------------------------------------------------
build_mupen64plus_next() {
if is_core_cached "CoreMupen64PlusNext" "$MUPEN_SHA"; then
    echo "Cache hit: CoreMupen64PlusNext.framework ($MUPEN_SHA)"
    verify_framework_binary "CoreMupen64PlusNext"
else
    echo "=== Building CoreMupen64PlusNext.framework ($MUPEN_SHA) ==="
    MUPEN_SRC="$WORK_DIR/mupen64plus-next"
    clone_pinned "$MUPEN_REPO" "$MUPEN_SHA" "$MUPEN_SRC"
    # Bundled libpng/zlib treat TARGET_OS_MAC (defined on iOS too) as classic Mac OS:
    # libpng includes <fp.h>, zlib redefines fdopen() and breaks the SDK's _stdio.h.
    grep -rlE "defined\(TARGET_OS_MAC\)" "$MUPEN_SRC/custom/dependencies" | while read -r dep_file; do
        sed -i '' -e 's/ || defined(TARGET_OS_MAC)//g' -e 's/defined(TARGET_OS_MAC) || //g' "$dep_file"
    done || true

    # platform=ios-arm64 enables ParaLLEl-RDP/RSP + LLE and disables the CPU dynarec (no JIT).
    make -C "$MUPEN_SRC"         platform=ios-arm64         IOSSDK="$IOSSDK"         -j"$CPU_COUNT"

    MUPEN_DYLIB="$(find "$MUPEN_SRC" -maxdepth 1 -name 'mupen64plus_next*libretro*.dylib' | head -n 1)"
    package_framework "CoreMupen64PlusNext" "com.kernelplay.core.mupen64plusnext" "$MUPEN_DYLIB" "$MUPEN_SHA"
fi
}

# ---------------------------------------------------------------------------
# 7. CoreSwanStation.framework (PS1 quality core: Vulkan HW renderer, upscaling, PGXP)
# ---------------------------------------------------------------------------
build_swanstation() {
if is_core_cached "CoreSwanStation" "$SWAN_SHA"; then
    echo "Cache hit: CoreSwanStation.framework ($SWAN_SHA)"
    verify_framework_binary "CoreSwanStation"
else
    echo "=== Building CoreSwanStation.framework ($SWAN_SHA) ==="
    SWAN_SRC="$WORK_DIR/swanstation"
    SWAN_BUILD="$WORK_DIR/swanstation-build-ios"
    rm -rf "$SWAN_BUILD"
    clone_pinned "$SWAN_REPO" "$SWAN_SHA" "$SWAN_SRC"
    git -C "$SWAN_SRC" submodule update --init --recursive --depth 1 || true

    cmake -S "$SWAN_SRC" -B "$SWAN_BUILD"         -DCMAKE_BUILD_TYPE=Release         -DCMAKE_POSITION_INDEPENDENT_CODE=ON         -DIOS=ON         -DCMAKE_SYSTEM_NAME=iOS         -DCMAKE_SYSTEM_PROCESSOR=arm64         -DCMAKE_OSX_SYSROOT="$IOSSDK"         -DCMAKE_OSX_ARCHITECTURES=arm64         -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0         -DCMAKE_C_FLAGS="-DIOS"         -DCMAKE_CXX_FLAGS="-DIOS"         -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local"
    cmake --build "$SWAN_BUILD" --target swanstation_libretro --parallel "$CPU_COUNT"

    SWAN_DYLIB="$(find "$SWAN_BUILD" -name 'swanstation_libretro*.dylib' | head -n 1)"
    package_framework "CoreSwanStation" "com.kernelplay.core.swanstation" "$SWAN_DYLIB" "$SWAN_SHA"
fi
}

# ---------------------------------------------------------------------------
# Build every core even if one fails, so a single CI run surfaces all errors.
# ---------------------------------------------------------------------------
FAILED_CORES=()
for builder in build_mgba build_pcsx build_snes9x build_melonds build_gpgx build_mupen64plus_next build_swanstation; do
    set +e
    ( set -euo pipefail; "$builder" )
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "::error::${builder} failed with exit code ${rc}"
        FAILED_CORES+=("$builder")
    fi
done

if [ "${#FAILED_CORES[@]}" -ne 0 ]; then
    echo "ERROR: core builds failed: ${FAILED_CORES[*]}" >&2
    exit 1
fi

echo "All 7 libretro iOS arm64 frameworks ready under $OUT_DIR"
