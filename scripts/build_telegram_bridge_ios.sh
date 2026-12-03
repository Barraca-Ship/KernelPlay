#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BRIDGE_DIR="$ROOT_DIR/Modules/TelegramMTProtoBridge"
OUT_ROOT="${1:-$ROOT_DIR/build/Telegram}"
# Resolve to an absolute path: the script cd's into BRIDGE_DIR before writing outputs.
mkdir -p "$OUT_ROOT"
OUT_ROOT="$(cd "$OUT_ROOT" && pwd)"
XCFRAMEWORK_PATH="$OUT_ROOT/KernelTelegramBridge.xcframework"
STAMP_FILE="$OUT_ROOT/.kernel-tg-sha"

SOURCE_SHA="$(
  cd "$BRIDGE_DIR"
  {
    git hash-object go.mod 2>/dev/null || shasum -a 256 go.mod
    find . -maxdepth 2 \( -name '*.go' -o -name '*.c' -o -name '*.h' -o -name 'module.modulemap' \) | sort | xargs shasum -a 256
  } | shasum -a 256 | awk '{print $1}'
)"

if [[ -d "$XCFRAMEWORK_PATH" && -f "$STAMP_FILE" && "$(cat "$STAMP_FILE")" == "$SOURCE_SHA" ]]; then
  echo "==> KernelTelegramBridge.xcframework cache hit ($SOURCE_SHA)"
  exit 0
fi

echo "==> Building KernelTelegramBridge.xcframework ($SOURCE_SHA)..."
mkdir -p "$OUT_ROOT/device/Headers" "$OUT_ROOT/simulator/Headers"
rm -rf "$XCFRAMEWORK_PATH"

cd "$BRIDGE_DIR"
# Ensure go.sum stays consistent inside CI/build environment
go mod tidy
go test -v ./...

cp -f include/kernel_telegram_bridge.h "$OUT_ROOT/device/Headers/"
cp -f include/module.modulemap "$OUT_ROOT/device/Headers/"
cp -f include/kernel_telegram_bridge.h "$OUT_ROOT/simulator/Headers/"
cp -f include/module.modulemap "$OUT_ROOT/simulator/Headers/"

IPHONE_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
IPHONE_CC="$(xcrun --sdk iphoneos --find clang) -arch arm64 -isysroot $IPHONE_SDK -miphoneos-version-min=17.0 -fembed-bitcode=off"

SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
SIM_CC="$(xcrun --sdk iphonesimulator --find clang) -arch arm64 -isysroot $SIM_SDK -mios-simulator-version-min=17.0"

echo "==> Compiling gotd/td c-archive for iphoneos/arm64..."
CGO_ENABLED=1 \
GOOS=ios \
GOARCH=arm64 \
CC="$IPHONE_CC" \
CGO_CFLAGS="-arch arm64 -isysroot $IPHONE_SDK -miphoneos-version-min=17.0" \
CGO_LDFLAGS="-arch arm64 -isysroot $IPHONE_SDK -miphoneos-version-min=17.0" \
go build -buildmode=c-archive -trimpath -ldflags="-s -w" -o "$OUT_ROOT/device/libKernelTelegramBridge.a" .

echo "==> Compiling gotd/td c-archive for iphonesimulator/arm64..."
CGO_ENABLED=1 \
GOOS=ios \
GOARCH=arm64 \
CC="$SIM_CC" \
CGO_CFLAGS="-arch arm64 -isysroot $SIM_SDK -mios-simulator-version-min=17.0" \
CGO_LDFLAGS="-arch arm64 -isysroot $SIM_SDK -mios-simulator-version-min=17.0" \
go build -buildmode=c-archive -trimpath -ldflags="-s -w" -o "$OUT_ROOT/simulator/libKernelTelegramBridge.a" .

lipo -info "$OUT_ROOT/device/libKernelTelegramBridge.a"
lipo -info "$OUT_ROOT/simulator/libKernelTelegramBridge.a"

echo "==> Packaging KernelTelegramBridge.xcframework..."
xcodebuild -create-xcframework \
  -library "$OUT_ROOT/device/libKernelTelegramBridge.a" \
  -headers "$OUT_ROOT/device/Headers" \
  -library "$OUT_ROOT/simulator/libKernelTelegramBridge.a" \
  -headers "$OUT_ROOT/simulator/Headers" \
  -output "$XCFRAMEWORK_PATH"

echo "$SOURCE_SHA" > "$STAMP_FILE"
echo "==> Done: $XCFRAMEWORK_PATH"
