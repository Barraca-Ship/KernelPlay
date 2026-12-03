#!/usr/bin/env bash
set -euo pipefail

# Phase 4A: builds PPSSPP (hrydgard/ppsspp, pinned tag) as a libretro core for
# iOS arm64 and packages it as the isolated KernelCorePPSSPP.framework.
#
# Patches applied on top of upstream (see scripts/ppsspp_patch/):
#   * KPCloudStreamFileLoader: FileLoader subclass that serves `csvfs://` paths
#     from the host-injected CSStreamVTable (2 MB blocks, 24 MB RAM LRU).
#   * ConstructFileLoader routes `csvfs://` to it.
#   * Exported `kp_ppsspp_set_stream_vtable` (dlsym'd by KernelCoreLibretro).
#   * VK_USE_PLATFORM_METAL_EXT so the libretro Vulkan path wires MoltenVK surfaces.
#
# The PPSSPP asset folder (compat.ini, flash0 fonts, ppge atlas, lang, shaders)
# is bundled inside the framework under `PPSSPP/` — all of it is GPL/CC data
# shipped by upstream, no PSP firmware or BIOS.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/build/Cores/iphoneos}"
WORK_DIR="${2:-$ROOT_DIR/build/CoreSources}"

PPSSPP_REPO="https://github.com/hrydgard/ppsspp.git"
PPSSPP_TAG="v1.20.4"
PPSSPP_SHA="fa50bb1976065c4f8b1b47af227d367fe9771555"

NAME="KernelCorePPSSPP"
BUNDLE_ID="com.kernelplay.core.ppsspp"
PATCH_DIR="$ROOT_DIR/scripts/ppsspp_patch"
CPU_COUNT="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

PATCH_HASH="$(cat "$PATCH_DIR"/* "$ROOT_DIR/scripts/build_ppsspp_ios.sh" \
    "$ROOT_DIR/Modules/CloudStreamVFS/include/cloud_stream_vfs.h" \
    "$ROOT_DIR/Modules/CoreAdapters/Cpp/CloudStreamReader.hpp" | shasum -a 256 | cut -c1-12)"
MARKER="${PPSSPP_SHA}-${PATCH_HASH}:ios=17.0"

mkdir -p "$OUT_DIR" "$WORK_DIR"
# Absolute paths: cmake resolves relative toolchain/source paths against the build dir.
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
FW_DIR="$OUT_DIR/${NAME}.framework"

if [ -f "$FW_DIR/.kernel-core-sha" ] && [ "$(cat "$FW_DIR/.kernel-core-sha")" = "$MARKER" ] && [ -f "$FW_DIR/$NAME" ]; then
    echo "=== ${NAME}.framework cached ($MARKER) ==="
    lipo -info "$FW_DIR/$NAME"
    exit 0
fi

SRC="$WORK_DIR/ppsspp"
rm -rf "$SRC"
echo "=== Cloning PPSSPP ${PPSSPP_TAG} (with submodules) ==="
git clone --depth 1 --branch "$PPSSPP_TAG" --recurse-submodules --shallow-submodules -j 8 "$PPSSPP_REPO" "$SRC"
HEAD_SHA="$(git -C "$SRC" rev-parse HEAD)"
if [ "$HEAD_SHA" != "$PPSSPP_SHA" ]; then
    echo "ERROR: ${PPSSPP_TAG} resolved to $HEAD_SHA, expected $PPSSPP_SHA" >&2
    exit 1
fi

echo "=== Applying KernelPlay CloudStream patch ==="
mkdir -p "$SRC/Core/FileLoaders/kp"
cp "$ROOT_DIR/Modules/CloudStreamVFS/include/cloud_stream_vfs.h" "$SRC/Core/FileLoaders/kp/"
cp "$ROOT_DIR/Modules/CoreAdapters/Cpp/CloudStreamReader.hpp" "$SRC/Core/FileLoaders/kp/"
cp "$PATCH_DIR/KPCloudStreamFileLoader.h" "$SRC/Core/FileLoaders/"

python3 - "$SRC" "$PATCH_DIR" <<'PY'
import pathlib, sys
src = pathlib.Path(sys.argv[1])
patch_dir = pathlib.Path(sys.argv[2])

loaders = src / "Core" / "Loaders.cpp"
text = loaders.read_text()
inc_anchor = '#include "Core/FileLoaders/LocalFileLoader.h"\n'
ret_anchor = '\treturn new LocalFileLoader(filename);\n}'
assert text.count(inc_anchor) == 1, "include anchor not found in Loaders.cpp"
assert text.count(ret_anchor) == 1, "ConstructFileLoader anchor not found in Loaders.cpp"
text = text.replace(inc_anchor, inc_anchor + '#include "Core/FileLoaders/KPCloudStreamFileLoader.h"\n')
text = text.replace(ret_anchor,
    '\tif (kp_ppsspp::IsCloudStreamPath(filename)) {\n'
    '\t\treturn new KPCloudStreamFileLoader(filename);\n'
    '\t}\n' + ret_anchor)
text += (patch_dir / "kp_loaders_append.cpp").read_text()
loaders.write_text(text)

deffile = src / "libretro" / "libretro.osx.def"
d = deffile.read_text()
if "_kp_ppsspp_set_stream_vtable" not in d:
    if not d.endswith("\n"):
        d += "\n"
    d += "_kp_ppsspp_set_stream_vtable\n"
deffile.write_text(d)
print("patched Loaders.cpp + libretro.osx.def")
PY

echo "=== Configuring PPSSPP libretro (iOS arm64, Vulkan/MoltenVK) ==="
BUILD="$SRC/build-ios-libretro"
cmake -S "$SRC" -B "$BUILD" \
    -DCMAKE_TOOLCHAIN_FILE="$SRC/cmake/Toolchains/ios.cmake" \
    -DIOS_PLATFORM=OS \
    -DLIBRETRO=ON \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-DVK_USE_PLATFORM_METAL_EXT" \
    -DCMAKE_CXX_FLAGS="-DVK_USE_PLATFORM_METAL_EXT"

echo "=== Building ppsspp_libretro ==="
cmake --build "$BUILD" --target ppsspp_libretro -j "$CPU_COUNT"

DYLIB="$(find "$BUILD" -name 'ppsspp_libretro*.dylib' -type f | head -n 1)"
if [ -z "$DYLIB" ]; then
    echo "ERROR: ppsspp_libretro dylib not produced" >&2
    exit 1
fi
echo "Built: $DYLIB"

if ! nm -gU "$DYLIB" | grep "_kp_ppsspp_set_stream_vtable" >/dev/null; then
    echo "ERROR: _kp_ppsspp_set_stream_vtable not exported" >&2
    exit 1
fi
if ! nm -gU "$DYLIB" | grep "_retro_load_game" >/dev/null; then
    echo "ERROR: _retro_load_game not exported" >&2
    exit 1
fi

echo "=== Packaging ${NAME}.framework ==="
rm -rf "$FW_DIR"
mkdir -p "$FW_DIR/PPSSPP"
cp "$DYLIB" "$FW_DIR/$NAME"
chmod +x "$FW_DIR/$NAME"
strip -x "$FW_DIR/$NAME" || true
install_name_tool -id "@rpath/${NAME}.framework/${NAME}" "$FW_DIR/$NAME"

# Bundle upstream assets (compat.ini is mandatory for the libretro core).
rsync -a --exclude 'debugger' --exclude '*.icns' \
    "$SRC/assets/" "$FW_DIR/PPSSPP/"
test -f "$FW_DIR/PPSSPP/compat.ini"

cat > "$FW_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>${NAME}</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${NAME}</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.20.4</string>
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
echo -n "$MARKER" > "$FW_DIR/.kernel-core-sha"

echo "=== Verifying ${NAME}.framework ==="
ARCH_INFO="$(lipo -info "$FW_DIR/$NAME")"
echo "  lipo: $ARCH_INFO"
[[ "$ARCH_INFO" == *"arm64"* ]] || { echo "ERROR: not arm64" >&2; exit 1; }
DEPS="$(otool -L "$FW_DIR/$NAME" | tail -n +2)"  # line 1 is the binary path itself
echo "$DEPS" | sed 's/^/  otool: /'
if echo "$DEPS" | grep -qE "(/opt/homebrew|/usr/local|/Users/)"; then
    echo "ERROR: links against host-local libraries" >&2
    exit 1
fi
du -sh "$FW_DIR" "$FW_DIR/$NAME" "$FW_DIR/PPSSPP"
