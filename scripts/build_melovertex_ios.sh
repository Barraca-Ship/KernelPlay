#!/usr/bin/env bash
set -euo pipefail

# Phase 4D: builds VertexSelection/MeloVertex (pinned commit, Ryujinx fork for iOS) as a NativeAOT
# dylib and wraps it into the isolated `KernelCoreMeloVertex.framework` (arm64) implementing
# `kernel_core_abi.h` (`kp_create_emulator_core`):
#   * `KernelPlay.MeloVertex.CloudCircularStorage : LibHac.Fs.IStorage` streams XCI/NSP/NCA from the
#     injected `CSStreamVTable` (4 MB blocks, 12 MB RAM ring) via `kpstream://` virtual paths.
#   * Vulkan through the shared `KernelPlay.app/Frameworks/MoltenVK.framework/MoltenVK`.
#   * RyujinxHelper (alerts/keyboard/callbacks) reimplemented in the shim, so iOS 17 stays supported.
#
# Outputs (flat, each signed on its own when the IPA is re-signed):
#   $OUT_DIR/KernelCoreMeloVertex.framework   shim + ABI entry point
#   $OUT_DIR/MeloVertexRyujinx.framework      NativeAOT Ryujinx.Headless.SDL2
#   $OUT_DIR/SDL2.framework                   MeloNX prebuilt SDL2 (ios-arm64)
#   $OUT_DIR/BreakpointJIT.framework          MeloNX prebuilt JIT helper

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/build/Cores/iphoneos}"
WORK_DIR="${2:-$ROOT_DIR/build/CoreSources}"

MELO_REPO="https://github.com/VertexSelection/MeloVertex.git"
MELO_SHA="fcd0dc995d3c7e104bcd8a2a0f779d91227be324"

NAME="KernelCoreMeloVertex"
BUNDLE_ID="com.kernelplay.core.melovertex"
MODULE_DIR="$ROOT_DIR/Modules/Cores/KernelCoreMeloVertex"
MIN_IOS="17.0"

PATCH_HASH="$( (
  shasum -a 256 \
    "$ROOT_DIR/scripts/build_melovertex_ios.sh" \
    "$ROOT_DIR/Modules/CloudStreamVFS/include/cloud_stream_vfs.h" \
    "$ROOT_DIR/Modules/CoreAdapters/include/kernel_core_abi.h" \
    "$MODULE_DIR/src/KernelMeloVertexAdapter.mm" \
    "$MODULE_DIR/patches/apply_kernelplay_patches.py" \
    "$MODULE_DIR/dotnet/HLE/KernelCloudStorage.cs" \
    "$MODULE_DIR/dotnet/Headless/KernelPlayExports.cs"
) | shasum -a 256 | cut -c1-12 )"
MARKER="${MELO_SHA}-${PATCH_HASH}:ios=${MIN_IOS}"

mkdir -p "$OUT_DIR" "$WORK_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
FW_DIR="$OUT_DIR/${NAME}.framework"
AOT_FW_DIR="$OUT_DIR/MeloVertexRyujinx.framework"
SDL_FW_DIR="$OUT_DIR/SDL2.framework"
JIT_FW_DIR="$OUT_DIR/BreakpointJIT.framework"

if [ -f "$FW_DIR/.kernel-core-sha" ] && [ "$(cat "$FW_DIR/.kernel-core-sha")" = "$MARKER" ] \
   && [ -f "$FW_DIR/$NAME" ] && [ -f "$AOT_FW_DIR/MeloVertexRyujinx" ] \
   && [ -f "$SDL_FW_DIR/SDL2" ] && [ -f "$JIT_FW_DIR/BreakpointJIT" ]; then
    echo "=== ${NAME}.framework cached ($MARKER) ==="
    lipo -info "$FW_DIR/$NAME" "$AOT_FW_DIR/MeloVertexRyujinx"
    exit 0
fi

command -v dotnet >/dev/null 2>&1 || { echo "ERROR: dotnet SDK 8 not found (actions/setup-dotnet)" >&2; exit 1; }
dotnet --info | sed -n '1,12p'

SRC="$WORK_DIR/MeloVertex"
rm -rf "$SRC"
echo "=== Fetching VertexSelection/MeloVertex ${MELO_SHA} ==="
git init -q "$SRC"
git -C "$SRC" remote add origin "$MELO_REPO"
# Only *.dylib files are LFS-tracked upstream and none of them are used here (SDL2/BreakpointJIT
# frameworks are plain git objects), so skip LFS smudging.
GIT_LFS_SKIP_SMUDGE=1 git -C "$SRC" fetch -q --depth 1 origin "$MELO_SHA"
GIT_LFS_SKIP_SMUDGE=1 git -C "$SRC" checkout -q FETCH_HEAD
HEAD_SHA="$(git -C "$SRC" rev-parse HEAD)"
if [ "$HEAD_SHA" != "$MELO_SHA" ]; then
    echo "ERROR: fetched $HEAD_SHA, expected $MELO_SHA" >&2
    exit 1
fi

echo "=== Applying KernelPlay patches (CloudCircularStorage, kpstream://, MoltenVK, data root) ==="
python3 "$MODULE_DIR/patches/apply_kernelplay_patches.py" "$SRC" "$MODULE_DIR"

echo "=== dotnet publish Ryujinx.Headless.SDL2 (NativeAOT, ios-arm64) ==="
PUBLISH_DIR="$WORK_DIR/melovertex-publish"
rm -rf "$PUBLISH_DIR"
(
  cd "$SRC"
  DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 \
  dotnet publish src/Ryujinx.Headless.SDL2 \
    -c Release \
    -r ios-arm64 \
    --self-contained true \
    -p:ExtraDefineConstants=DISABLE_UPDATER \
    -o "$PUBLISH_DIR"
)

AOT_DYLIB="$(find "$PUBLISH_DIR" -maxdepth 1 -name 'Ryujinx.Headless.SDL2.dylib' -print -quit)"
if [ -z "$AOT_DYLIB" ]; then
    AOT_DYLIB="$(find "$SRC/src/Ryujinx.Headless.SDL2/bin" -path '*ios-arm64*' -name 'Ryujinx.Headless.SDL2.dylib' -print -quit)"
fi
if [ -z "$AOT_DYLIB" ] || [ ! -f "$AOT_DYLIB" ]; then
    echo "ERROR: NativeAOT output Ryujinx.Headless.SDL2.dylib not found" >&2
    find "$PUBLISH_DIR" -maxdepth 2 | head -50 >&2 || true
    exit 1
fi
echo "  NativeAOT dylib: $AOT_DYLIB ($(du -h "$AOT_DYLIB" | cut -f1))"

write_plist() {
    local dir="$1" exe="$2" bundle_id="$3"
    cat > "$dir/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>${exe}</string>
	<key>CFBundleIdentifier</key>
	<string>${bundle_id}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${exe}</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>4.3.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>${MIN_IOS}</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>iPhoneOS</string>
	</array>
</dict>
</plist>
EOF
}

echo "=== Packaging MeloVertexRyujinx.framework ==="
rm -rf "$AOT_FW_DIR"
mkdir -p "$AOT_FW_DIR"
cp -f "$AOT_DYLIB" "$AOT_FW_DIR/MeloVertexRyujinx"
chmod 755 "$AOT_FW_DIR/MeloVertexRyujinx"
install_name_tool -id "@rpath/MeloVertexRyujinx.framework/MeloVertexRyujinx" "$AOT_FW_DIR/MeloVertexRyujinx"
codesign -f -s - "$AOT_FW_DIR/MeloVertexRyujinx" >/dev/null 2>&1 || true
write_plist "$AOT_FW_DIR" "MeloVertexRyujinx" "com.kernelplay.core.melovertex.ryujinx"

EXPORTS="$(nm -gU "$AOT_FW_DIR/MeloVertexRyujinx")"
for sym in main_ryujinx_sdl set_native_window initialize install_firmware installed_firmware_version \
           free_firmware_version pause_emulation stop_emulation get_current_fps attach_gamepad detach_gamepad \
           set_gamepad_button_state set_gamepad_stick_axis \
           kp_melo_register_stream kp_melo_unregister_stream kp_melo_configure_native_paths; do
    if ! grep -qE "[[:space:]]_${sym}\$" <<<"$EXPORTS"; then
        echo "ERROR: MeloVertexRyujinx does not export _${sym}" >&2
        exit 1
    fi
done
echo "  NativeAOT exports verified"

DEPS_DIR="$SRC/src/MeloNX/MeloNX/Dependencies"

echo "=== Packaging SDL2.framework (MeloNX prebuilt, ios-arm64) ==="
rm -rf "$SDL_FW_DIR"
mkdir -p "$SDL_FW_DIR"
SDL_SRC="$DEPS_DIR/XCFrameworks/SDL2.xcframework/ios-arm64/SDL2.framework"
cp -f "$SDL_SRC/SDL2" "$SDL_FW_DIR/SDL2"
cp -f "$SDL_SRC/Info.plist" "$SDL_FW_DIR/Info.plist"
[ -f "$SDL_SRC/default.metallib" ] && cp -f "$SDL_SRC/default.metallib" "$SDL_FW_DIR/"

echo "=== Packaging BreakpointJIT.framework (MeloNX prebuilt) ==="
rm -rf "$JIT_FW_DIR"
mkdir -p "$JIT_FW_DIR"
JIT_SRC="$DEPS_DIR/Dynamic Libraries/BreakpointJIT.framework"
cp -f "$JIT_SRC/BreakpointJIT" "$JIT_FW_DIR/BreakpointJIT"
cp -f "$JIT_SRC/Info.plist" "$JIT_FW_DIR/Info.plist"

echo "=== Building ${NAME}.framework (shim) ==="
rm -rf "$FW_DIR"
mkdir -p "$FW_DIR"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANGXX="$(xcrun --sdk iphoneos --find clang++)"
"$CLANGXX" \
    -arch arm64 -isysroot "$SDK" -miphoneos-version-min="$MIN_IOS" \
    -std=c++20 -fobjc-arc -O2 -fvisibility=hidden -fPIC \
    -I"$ROOT_DIR/Modules/CoreAdapters/include" \
    -I"$ROOT_DIR/Modules/CloudStreamVFS/include" \
    -dynamiclib \
    -install_name "@rpath/${NAME}.framework/${NAME}" \
    -Wl,-rpath,@loader_path/.. \
    -framework Foundation -framework UIKit -framework QuartzCore -framework CoreFoundation -framework CoreGraphics \
    -o "$FW_DIR/$NAME" \
    "$MODULE_DIR/src/KernelMeloVertexAdapter.mm"
codesign -f -s - "$FW_DIR/$NAME" >/dev/null 2>&1 || true
write_plist "$FW_DIR" "$NAME" "$BUNDLE_ID"

SHIM_EXPORTS="$(nm -gU "$FW_DIR/$NAME")"
for sym in kp_create_emulator_core showKeyboardAlert showAlert getKeyboardInput clearKeyboardInput \
           TriggerCallback TriggerCallbackWithData; do
    if ! grep -qE "[[:space:]]_${sym}\$" <<<"$SHIM_EXPORTS"; then
        echo "ERROR: ${NAME} does not export _${sym}" >&2
        exit 1
    fi
done
echo -n "$MARKER" > "$FW_DIR/.kernel-core-sha"

echo "=== Verifying ${NAME} framework set ==="
for bin in "$FW_DIR/$NAME" "$AOT_FW_DIR/MeloVertexRyujinx" "$SDL_FW_DIR/SDL2" "$JIT_FW_DIR/BreakpointJIT"; do
    ARCH_INFO="$(lipo -info "$bin")"
    echo "  lipo: $ARCH_INFO"
    [[ "$ARCH_INFO" == *"arm64"* ]] || { echo "ERROR: $bin is not arm64" >&2; exit 1; }
    DEPS="$(otool -L "$bin" | tail -n +2)"
    echo "$DEPS" | sed 's/^/  otool: /'
    if grep -qE "(/opt/homebrew|/usr/local|/Users/)" <<<"$DEPS"; then
        echo "ERROR: $bin links against host-local libraries" >&2
        exit 1
    fi
done
du -sh "$FW_DIR" "$AOT_FW_DIR" "$SDL_FW_DIR" "$JIT_FW_DIR"
