#!/usr/bin/env bash
set -euo pipefail

# Fetches the official Khronos MoltenVK release (iOS) once and lays it out as:
#   build/MoltenVK/MoltenVK.framework   (dynamic, ios-arm64, embedded in the IPA)
#   build/MoltenVK/include              (vulkan/, vk_video/, MoltenVK/ headers)
# Shared by every Vulkan core (PPSSPP, Azahar, Dolphin, MeloVertex).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT_DIR/build/MoltenVK}"
VERSION="v1.4.2"
URL="https://github.com/KhronosGroup/MoltenVK/releases/download/${VERSION}/MoltenVK-ios.tar"

if [ -f "$OUT/.version" ] && [ "$(cat "$OUT/.version")" = "$VERSION" ] \
    && [ -f "$OUT/MoltenVK.framework/MoltenVK" ] && [ -f "$OUT/include/vulkan/vulkan.h" ]; then
    echo "=== MoltenVK ${VERSION} cached ==="
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "=== Downloading MoltenVK ${VERSION} (iOS) ==="
curl -fsSL --retry 3 -o "$TMP/MoltenVK-ios.tar" "$URL"
mkdir -p "$TMP/x"
tar -xf "$TMP/MoltenVK-ios.tar" -C "$TMP/x"

FW="$(find "$TMP/x" -type d -path '*dynamic*' -path '*ios-arm64/MoltenVK.framework' | grep -v simulator | head -n 1)"
INC="$(find "$TMP/x" -type f -path '*/include/vulkan/vulkan.h' | head -n 1)"
if [ -z "$FW" ] || [ -z "$INC" ]; then
    echo "ERROR: unexpected MoltenVK archive layout" >&2
    find "$TMP/x" -maxdepth 5 | head -50 >&2
    exit 1
fi
INC_DIR="$(dirname "$(dirname "$INC")")"

rm -rf "$OUT"
mkdir -p "$OUT"
cp -R "$FW" "$OUT/MoltenVK.framework"
cp -R "$INC_DIR" "$OUT/include"
echo -n "$VERSION" > "$OUT/.version"

ARCH="$(lipo -info "$OUT/MoltenVK.framework/MoltenVK")"
echo "  lipo: $ARCH"
[[ "$ARCH" == *"arm64"* ]] || { echo "ERROR: MoltenVK not arm64" >&2; exit 1; }
otool -D "$OUT/MoltenVK.framework/MoltenVK"
du -sh "$OUT/MoltenVK.framework"
