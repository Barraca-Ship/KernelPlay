#!/usr/bin/env bash
set -euo pipefail

# Phase 4B: builds Azahar (azahar-emu/azahar, pinned tag) as a libretro core for
# iOS arm64 and packages it as the isolated KernelCoreAzahar.framework.
#
# Recipe mirrors upstream's own `libretro-ios` CI job (.github/workflows/libretro.yml)
# plus these KernelPlay patches:
#   * HAVE_LIBRETRO_VFS on iOS (upstream enables it only on Android): every
#     FileUtil::IOFile goes through the frontend VFS, so `csvfs://<game>.zcci|cci|3ds`
#     is served by KernelCoreLibretro's VFS bridge straight from the CloudStream cache.
#   * Dynarmic (use_cpu_jit) is honoured on iOS when the frontend reports
#     RETRO_ENVIRONMENT_GET_JIT_CAPABLE (CS_DEBUGGED); upstream hard-codes it off.
#
# Rendering is Vulkan through the shared MoltenVK.framework (frontend-owned device,
# negotiated with the core's retro_hw_render_context_negotiation_interface_vulkan).
# No 3DS firmware, keys or system archives are bundled: users import them into
# Documents/System/3ds/ from Ajustes > Archivos del sistema.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/build/Cores/iphoneos}"
WORK_DIR="${2:-$ROOT_DIR/build/CoreSources}"

AZAHAR_REPO="https://github.com/azahar-emu/azahar.git"
AZAHAR_TAG="2127.1"
AZAHAR_SHA="b354888d38e94d3d0df487ffa8be5759b1741ff4"

NAME="KernelCoreAzahar"
BUNDLE_ID="com.kernelplay.core.azahar"
CPU_COUNT="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

PATCH_HASH="$(shasum -a 256 "$ROOT_DIR/scripts/build_azahar_ios.sh" | cut -c1-12)"
MARKER="${AZAHAR_SHA}-${PATCH_HASH}:ios=17.0"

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

SRC="$WORK_DIR/azahar"
rm -rf "$SRC"
echo "=== Cloning Azahar ${AZAHAR_TAG} (with submodules) ==="
git clone --depth 1 --branch "$AZAHAR_TAG" --recurse-submodules --shallow-submodules -j 8 "$AZAHAR_REPO" "$SRC"
HEAD_SHA="$(git -C "$SRC" rev-parse HEAD)"
if [ "$HEAD_SHA" != "$AZAHAR_SHA" ]; then
    echo "ERROR: ${AZAHAR_TAG} resolved to $HEAD_SHA, expected $AZAHAR_SHA" >&2
    exit 1
fi

echo "=== Applying KernelPlay patches ==="
python3 - "$SRC" <<'PY'
import pathlib, sys
src = pathlib.Path(sys.argv[1])

def patch(rel, old, new, count=1):
    p = src / rel
    t = p.read_text()
    n = t.count(old)
    assert n == count, f"{rel}: expected {count} anchor(s), found {n}: {old[:60]!r}"
    p.write_text(t.replace(old, new))

# 1. Build libretro-common (filestream VFS) for iOS too.
patch("externals/CMakeLists.txt",
      "  if (ANDROID)\n    add_subdirectory(libretro-common EXCLUDE_FROM_ALL)\n  endif()",
      "  if (ANDROID OR IOS)\n    add_subdirectory(libretro-common EXCLUDE_FROM_ALL)\n  endif()")

# 2. Route all file I/O through the frontend VFS on iOS.
patch("src/citra_libretro/CMakeLists.txt",
      "if(IOS)\n  target_compile_definitions(citra_libretro_common PRIVATE IOS)\n",
      "if(IOS)\n"
      "  target_compile_definitions(citra_common PRIVATE HAVE_LIBRETRO_VFS)\n"
      "  target_compile_definitions(citra_core PRIVATE HAVE_LIBRETRO_VFS)\n"
      "  target_compile_definitions(video_core PRIVATE HAVE_LIBRETRO_VFS)\n"
      "  target_compile_definitions(citra_libretro_common PRIVATE HAVE_LIBRETRO_VFS)\n"
      "  target_compile_definitions(citra_libretro PRIVATE HAVE_LIBRETRO_VFS)\n"
      "  target_link_libraries(citra_common PRIVATE libretro_common)\n"
      "  target_link_libraries(citra_core PRIVATE libretro_common)\n"
      "  target_link_libraries(video_core PRIVATE libretro_common)\n"
      "  target_link_libraries(citra_libretro_common PRIVATE libretro_common)\n"
      "  target_link_libraries(citra_libretro PRIVATE libretro_common)\n"
      "  target_compile_definitions(citra_libretro_common PRIVATE IOS)\n")

# 3. Dynarmic only when the frontend says JIT is usable (CS_DEBUGGED).
patch("src/citra_libretro/core_settings.cpp",
      "    Settings::values.use_cpu_jit =\n#ifdef IOS\n        false;\n#else",
      "    Settings::values.use_cpu_jit =\n#ifdef IOS\n"
      "        LibRetro::CanUseJIT() &&\n"
      "        LibRetro::FetchVariable(config::cpu::use_cpu_jit, config::enabled) == config::enabled;\n"
      "#else")
print("patched externals/CMakeLists.txt, citra_libretro/CMakeLists.txt, core_settings.cpp")
PY

echo "=== Configuring Azahar libretro (iOS arm64, Vulkan/MoltenVK) ==="
BUILD="$SRC/build-ios-libretro"
cmake -S "$SRC" -B "$BUILD" \
    -DENABLE_LIBRETRO=ON \
    -DENABLE_VULKAN=ON \
    -DENABLE_OPENGL=OFF \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_C_FLAGS=-DIOS \
    -DCMAKE_CXX_FLAGS=-DIOS \
    -DIOS=ON \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCITRA_USE_PRECOMPILED_HEADERS=OFF \
    -DCITRA_WARNINGS_AS_ERRORS=OFF \
    -DENABLE_OPT=OFF

echo "=== Building azahar_libretro ==="
cmake --build "$BUILD" --target citra_libretro --config Release -j "$CPU_COUNT"

DYLIB="$(find "$BUILD" -name 'azahar_libretro*.dylib' -type f | head -n 1)"
if [ -z "$DYLIB" ]; then
    echo "ERROR: azahar_libretro dylib not produced" >&2
    exit 1
fi
echo "Built: $DYLIB"

for sym in _retro_load_game _retro_run _retro_set_environment; do
    if ! nm -gU "$DYLIB" | grep " ${sym}\$" >/dev/null; then
        echo "ERROR: ${sym} not exported" >&2
        exit 1
    fi
done

echo "=== Packaging ${NAME}.framework ==="
rm -rf "$FW_DIR"
mkdir -p "$FW_DIR"
cp "$DYLIB" "$FW_DIR/$NAME"
chmod +x "$FW_DIR/$NAME"
strip -x "$FW_DIR/$NAME" || true
install_name_tool -id "@rpath/${NAME}.framework/${NAME}" "$FW_DIR/$NAME"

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
	<string>${AZAHAR_TAG}</string>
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
du -sh "$FW_DIR" "$FW_DIR/$NAME"
