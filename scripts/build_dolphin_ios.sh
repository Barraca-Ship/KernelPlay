#!/usr/bin/env bash
set -euo pipefail

# Phase 4C: builds OatmealDome/dolphin-ios (pinned commit) internal C++ libraries (`common`,
# `core`, `discio`, `videocommon`, `videovulkan`, `audiocommon`, `inputcommon`, `uicommon`)
# into the isolated `KernelCoreDolphin.framework` (arm64) implementing `kernel_core_abi.h`
# (`kp_create_emulator_core`) with:
#   * `DiscIO::CloudBlobReader : DiscIO::BlobReader` + `File::IOFile` / `File::FileInfo`
#     `csvfs://` streaming over `CSStreamVTable` (2 MB blocks, max 24 MB LRU in RAM).
#   * Direct Vulkan presentation via shared `MoltenVK.framework/MoltenVK` onto `CAMetalLayer`.
#   * Modern iOS JIT (`CS_DEBUGGED` + iOS 26 TXM LuckTXM/LuckNoTXM/Legacy) + CachedInterpreter.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/build/Cores/iphoneos}"
WORK_DIR="${2:-$ROOT_DIR/build/CoreSources}"

DOLPHIN_REPO="https://github.com/OatmealDome/dolphin-ios.git"
DOLPHIN_SHA="7cac54161659421ed95c2cd1c0b0746539a4cd38"

NAME="KernelCoreDolphin"
BUNDLE_ID="com.kernelplay.core.dolphin"
CPU_COUNT="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

SKIP_SUBMODULES="Externals/Qt Externals/FFmpeg-bin Externals/gtest Externals/libadrenotools"

PATCH_HASH="$( (
  shasum -a 256 \
    "$ROOT_DIR/scripts/build_dolphin_ios.sh" \
    "$ROOT_DIR/Modules/CloudStreamVFS/include/cloud_stream_vfs.h" \
    "$ROOT_DIR/Modules/CoreAdapters/include/kernel_core_abi.h" \
    "$ROOT_DIR/Modules/CoreAdapters/Cpp/CloudStreamReader.hpp" \
    "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/include/KernelDolphinHooks.h" \
    "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelDolphinHooks.cpp" \
    "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelCloudBlobReader.hpp" \
    "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelCloudBlobReader.cpp" \
    "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelDolphinAdapter.mm"
) | shasum -a 256 | cut -c1-12 )"
MARKER="${DOLPHIN_SHA}-${PATCH_HASH}:ios=17.0"

mkdir -p "$OUT_DIR" "$WORK_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
FW_DIR="$OUT_DIR/${NAME}.framework"

if [ -f "$FW_DIR/.kernel-core-sha" ] && [ "$(cat "$FW_DIR/.kernel-core-sha")" = "$MARKER" ] && [ -f "$FW_DIR/$NAME" ]; then
    echo "=== ${NAME}.framework cached ($MARKER) ==="
    lipo -info "$FW_DIR/$NAME"
    exit 0
fi

if ! command -v ninja >/dev/null 2>&1; then
    echo "=== Installing ninja via Homebrew ==="
    brew install ninja
fi

SRC="$WORK_DIR/dolphin-ios"
rm -rf "$SRC"
echo "=== Fetching OatmealDome/dolphin-ios ${DOLPHIN_SHA} ==="
git init -q "$SRC"
git -C "$SRC" remote add origin "$DOLPHIN_REPO"
git -C "$SRC" fetch -q --depth 1 origin "$DOLPHIN_SHA"
git -C "$SRC" checkout -q FETCH_HEAD
HEAD_SHA="$(git -C "$SRC" rev-parse HEAD)"
if [ "$HEAD_SHA" != "$DOLPHIN_SHA" ]; then
    echo "ERROR: fetched $HEAD_SHA, expected $DOLPHIN_SHA" >&2
    exit 1
fi

echo "=== Initialising submodules (skipping desktop/test submodules) ==="
SUBMODULES=()
while read -r path; do
    skip=0
    for s in $SKIP_SUBMODULES; do
        [ "$path" = "$s" ] && skip=1
    done
    [ "$skip" = 0 ] && SUBMODULES+=("$path")
done < <(git -C "$SRC" config -f .gitmodules --get-regexp '^submodule\..*\.path$' | awk '{print $2}')
git -C "$SRC" submodule update --init --depth 1 --jobs 8 -- "${SUBMODULES[@]}"

echo "=== Copying KernelCoreDolphin adapter & CloudBlobReader sources ==="
cp "$ROOT_DIR/Modules/CloudStreamVFS/include/cloud_stream_vfs.h" "$SRC/Source/Core/Common/cloud_stream_vfs.h"
cp "$ROOT_DIR/Modules/CloudStreamVFS/include/cloud_stream_vfs.h" "$SRC/Source/iOS/Library/cloud_stream_vfs.h"
cp "$ROOT_DIR/Modules/CoreAdapters/Cpp/CloudStreamReader.hpp" "$SRC/Source/Core/Common/CloudStreamReader.hpp"
cp "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/include/KernelDolphinHooks.h" "$SRC/Source/Core/Common/KernelDolphinHooks.h"
cp "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelDolphinHooks.cpp" "$SRC/Source/Core/Common/KernelDolphinHooks.cpp"
cp "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelCloudBlobReader.hpp" "$SRC/Source/Core/DiscIO/KernelCloudBlobReader.hpp"
cp "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelCloudBlobReader.cpp" "$SRC/Source/Core/DiscIO/KernelCloudBlobReader.cpp"
cp "$ROOT_DIR/Modules/CoreAdapters/include/kernel_core_abi.h" "$SRC/Source/iOS/Library/kernel_core_abi.h"
cp "$ROOT_DIR/Modules/CoreAdapters/include/kernel_core_achievements.h" "$SRC/Source/iOS/Library/kernel_core_achievements.h"
cp "$ROOT_DIR/Modules/Cores/KernelCoreLibretro/include/libretro.h" "$SRC/Source/iOS/Library/libretro.h"
cp "$ROOT_DIR/Modules/Cores/KernelCoreDolphin/src/KernelDolphinAdapter.mm" "$SRC/Source/iOS/Library/KernelDolphinAdapter.mm"

echo "=== Applying KernelPlay CloudBlobReader & Audio patches ==="
python3 - "$SRC" <<'PY'
import pathlib, sys

src = pathlib.Path(sys.argv[1])

def patch(rel, old, new, count=1):
    p = src / rel
    t = p.read_text()
    n = t.count(old)
    assert n == count, f"{rel}: expected {count} anchor(s), found {n}: {old[:80]!r}"
    p.write_text(t.replace(old, new, count))

# 1. Compile KernelDolphinHooks.cpp inside `common`.
patch(
    "Source/Core/Common/CMakeLists.txt",
    "  Analytics.cpp\n  Analytics.h\n",
    "  Analytics.cpp\n  Analytics.h\n  KernelDolphinHooks.cpp\n  KernelDolphinHooks.h\n",
)

# 2. Compile KernelCloudBlobReader.cpp inside `discio`.
patch(
    "Source/Core/DiscIO/CMakeLists.txt",
    "  Blob.cpp\n  Blob.h\n",
    "  Blob.cpp\n  Blob.h\n  KernelCloudBlobReader.cpp\n  KernelCloudBlobReader.hpp\n",
)

# 3. Allow SetSysDirectory on iOS as well so KernelCoreDolphin can load Sys/ from Frameworks/Documents.
patch(
    "Source/Core/Common/FileUtil.h",
    "#ifdef ANDROID\nvoid SetSysDirectory(const std::string& path);",
    "#if defined(ANDROID) || defined(IPHONEOS)\nvoid SetSysDirectory(const std::string& path);\n#endif\n#ifdef ANDROID",
)

# 4. FileUtil.cpp: FileInfo virtual size/exists for `csvfs://` and SetSysDirectory on IPHONEOS.
patch(
    "Source/Core/Common/FileUtil.cpp",
    "#include \"Common/FileUtil.h\"\n",
    "#include \"Common/FileUtil.h\"\n#include \"Common/KernelDolphinHooks.h\"\n",
)
patch(
    "Source/Core/Common/FileUtil.cpp",
    "#ifdef ANDROID\nstatic std::string s_android_sys_directory;",
    "#ifdef IPHONEOS\nstatic std::string s_ios_sys_directory;\n#endif\n#ifdef ANDROID\nstatic std::string s_android_sys_directory;",
)
patch(
    "Source/Core/Common/FileUtil.cpp",
    "  else\n#endif\n  {\n    const auto fs_path = StringToPath(path);",
    "  else\n#endif\n#ifdef IPHONEOS\n  if (kp_dolphin_cloud_is_virtual_path(path))\n  {\n    const int64_t sz = kp_dolphin_cloud_get_size(path);\n    m_status.type(fs::file_type::regular);\n    m_size = sz > 0 ? static_cast<u64>(sz) : 0;\n    m_exists = sz > 0;\n  }\n  else\n#endif\n  {\n    const auto fs_path = StringToPath(path);",
)
patch(
    "Source/Core/Common/FileUtil.cpp",
    "#if defined(__APPLE__)\n  const std::string sys_directory = GetBundleDirectory() + DIR_SEP SYSDATA_DIR DIR_SEP;",
    "#if defined(IPHONEOS)\n  if (!s_ios_sys_directory.empty())\n    return s_ios_sys_directory;\n#endif\n#if defined(__APPLE__)\n  const std::string sys_directory = GetBundleDirectory() + DIR_SEP SYSDATA_DIR DIR_SEP;",
)
patch(
    "Source/Core/Common/FileUtil.cpp",
    "#ifdef ANDROID\nvoid SetSysDirectory(const std::string& path)\n{",
    "#ifdef IPHONEOS\nvoid SetSysDirectory(const std::string& path)\n{\n  s_ios_sys_directory = path;\n}\n#endif\n#ifdef ANDROID\nvoid SetSysDirectory(const std::string& path)\n{",
)

# 5. IOFile.h: route read-only `csvfs://` handles through `kp_dolphin_cloud_*`.
patch(
    "Source/Core/Common/IOFile.h",
    "  IOFile Duplicate(const char openmode[]) const;\n",
    "  IOFile Duplicate(const char openmode[]) const;\n  void SetCloudHandle(void* cloud_handle);\n  bool ReadCloudBytes(void* data, size_t length, size_t* num_read);\n",
)
patch(
    "Source/Core/Common/IOFile.h",
    "  template <typename T>\n  requires(std::is_trivially_copyable_v<T>)\n  bool ReadArray(T* elements, size_t count, size_t* num_read = nullptr)\n  {\n    size_t read_count = 0;\n    if (!IsOpen() || count != (read_count = std::fread(elements, sizeof(T), count, m_file)))\n      m_good = false;\n\n    if (num_read)\n      *num_read = read_count;\n\n    return m_good;\n  }",
    "  template <typename T>\n  requires(std::is_trivially_copyable_v<T>)\n  bool ReadArray(T* elements, size_t count, size_t* num_read = nullptr)\n  {\n    if (m_cloud_handle)\n    {\n      size_t bytes_read = 0;\n      const bool ok = ReadCloudBytes(elements, count * sizeof(T), &bytes_read);\n      const size_t elems_read = bytes_read / sizeof(T);\n      if (num_read)\n        *num_read = elems_read;\n      m_good = ok && elems_read == count;\n      return m_good;\n    }\n    size_t read_count = 0;\n    if (!IsOpen() || count != (read_count = std::fread(elements, sizeof(T), count, m_file)))\n      m_good = false;\n\n    if (num_read)\n      *num_read = read_count;\n\n    return m_good;\n  }",
)
patch(
    "Source/Core/Common/IOFile.h",
    "  bool IsOpen() const { return nullptr != m_file; }",
    "  bool IsOpen() const { return nullptr != m_file || nullptr != m_cloud_handle; }",
)
patch(
    "Source/Core/Common/IOFile.h",
    "  void ClearError()\n  {\n    m_good = true;\n    if (IsOpen())\n      std::clearerr(m_file);\n  }",
    "  void ClearError()\n  {\n    m_good = true;\n    if (m_file != nullptr)\n      std::clearerr(m_file);\n  }",
)
patch(
    "Source/Core/Common/IOFile.h",
    "private:\n  std::FILE* m_file;\n  bool m_good;\n};",
    "private:\n  std::FILE* m_file;\n  void* m_cloud_handle = nullptr;\n  bool m_good;\n};",
)

# 6. IOFile.cpp: implement cloud handle open, close, swap, duplicate, seek, tell, size, read.
patch(
    "Source/Core/Common/IOFile.cpp",
    "#include \"Common/FileUtil.h\"\n",
    "#include \"Common/FileUtil.h\"\n#include \"Common/KernelDolphinHooks.h\"\n",
)
patch(
    "Source/Core/Common/IOFile.cpp",
    "void IOFile::Swap(IOFile& other) noexcept\n{\n  std::swap(m_file, other.m_file);\n  std::swap(m_good, other.m_good);\n}",
    "void IOFile::Swap(IOFile& other) noexcept\n{\n  std::swap(m_file, other.m_file);\n  std::swap(m_cloud_handle, other.m_cloud_handle);\n  std::swap(m_good, other.m_good);\n}",
)
patch(
    "Source/Core/Common/IOFile.cpp",
    "bool IOFile::Open(const std::string& filename, const char openmode[],\n                  [[maybe_unused]] SharedAccess sh)\n{\n  Close();",
    "bool IOFile::Open(const std::string& filename, const char openmode[],\n                  [[maybe_unused]] SharedAccess sh)\n{\n  Close();\n  if (kp_dolphin_cloud_is_virtual_path(filename.c_str()))\n  {\n    if (openmode[0] == 'r')\n    {\n      m_cloud_handle = kp_dolphin_cloud_open(filename.c_str());\n      m_good = (m_cloud_handle != nullptr);\n    }\n    else\n    {\n      m_good = false;\n    }\n    return m_good;\n  }",
)
patch(
    "Source/Core/Common/IOFile.cpp",
    "bool IOFile::Close()\n{\n  if (!IsOpen() || 0 != std::fclose(m_file))\n    m_good = false;\n\n  m_file = nullptr;\n  return m_good;\n}",
    "bool IOFile::Close()\n{\n  if (m_cloud_handle != nullptr)\n  {\n    kp_dolphin_cloud_close(m_cloud_handle);\n    m_cloud_handle = nullptr;\n    return m_good;\n  }\n  if (!IsOpen() || 0 != std::fclose(m_file))\n    m_good = false;\n\n  m_file = nullptr;\n  return m_good;\n}\n\nvoid IOFile::SetCloudHandle(void* cloud_handle)\n{\n  Close();\n  ClearError();\n  m_cloud_handle = cloud_handle;\n}\n\nbool IOFile::ReadCloudBytes(void* data, size_t length, size_t* num_read)\n{\n  if (!m_cloud_handle)\n    return false;\n  return kp_dolphin_cloud_read(m_cloud_handle, data, length, num_read);\n}",
)
patch(
    "Source/Core/Common/IOFile.cpp",
    "IOFile IOFile::Duplicate(const char openmode[]) const\n{\n#ifdef _WIN32",
    "IOFile IOFile::Duplicate(const char openmode[]) const\n{\n  if (m_cloud_handle != nullptr)\n  {\n    IOFile copy;\n    copy.SetCloudHandle(kp_dolphin_cloud_duplicate(m_cloud_handle));\n    return copy;\n  }\n#ifdef _WIN32",
)
patch(
    "Source/Core/Common/IOFile.cpp",
    "u64 IOFile::GetSize() const\n{\n  if (IsOpen())\n    return File::GetSize(m_file);\n  else\n    return 0;\n}",
    "u64 IOFile::GetSize() const\n{\n  if (m_cloud_handle != nullptr)\n    return kp_dolphin_cloud_size(m_cloud_handle);\n  if (IsOpen())\n    return File::GetSize(m_file);\n  else\n    return 0;\n}",
)
patch(
    "Source/Core/Common/IOFile.cpp",
    "  if (!IsOpen() || 0 != fseeko(m_file, offset, fseek_origin))\n    m_good = false;",
    "  if (m_cloud_handle != nullptr)\n  {\n    if (!kp_dolphin_cloud_seek(m_cloud_handle, offset, fseek_origin))\n      m_good = false;\n    return m_good;\n  }\n  if (!IsOpen() || 0 != fseeko(m_file, offset, fseek_origin))\n    m_good = false;",
)
patch(
    "Source/Core/Common/IOFile.cpp",
    "u64 IOFile::Tell() const\n{\n  if (IsOpen())\n    return ftello(m_file);\n  else\n    return UINT64_MAX;\n}",
    "u64 IOFile::Tell() const\n{\n  if (m_cloud_handle != nullptr)\n    return kp_dolphin_cloud_tell(m_cloud_handle);\n  if (IsOpen())\n    return ftello(m_file);\n  else\n    return UINT64_MAX;\n}",
)

# 7. DiscIO/Blob.cpp: instantiate CloudBlobReader for plain `csvfs://` images.
patch(
    "Source/Core/DiscIO/Blob.cpp",
    "#include \"Common/IOFile.h\"\n",
    "#include \"Common/IOFile.h\"\n#include \"Common/KernelDolphinHooks.h\"\n",
)
patch(
    "Source/Core/DiscIO/Blob.cpp",
    "#include \"DiscIO/FileBlob.h\"\n",
    "#include \"DiscIO/FileBlob.h\"\n#include \"DiscIO/KernelCloudBlobReader.hpp\"\n",
)
patch(
    "Source/Core/DiscIO/Blob.cpp",
    "  default:\n    if (auto directory_blob = DirectoryBlobReader::Create(filename))",
    "  default:\n    if (kp_dolphin_cloud_is_virtual_path(filename.c_str()))\n      return CreateCloudBlobReader(filename);\n    if (auto directory_blob = DirectoryBlobReader::Create(filename))",
)

# 8. AudioCommon.cpp: bridge Dolphin Mixer straight into KPCoreInitParams.on_audio_samples.
patch(
    "Source/Core/AudioCommon/AudioCommon.cpp",
    "#include \"Common/FileUtil.h\"\n",
    "#include \"Common/FileUtil.h\"\n#include \"Common/KernelDolphinHooks.h\"\n#include <atomic>\n#include <chrono>\n#include <thread>\n#include <vector>\n",
)
patch(
    "Source/Core/AudioCommon/AudioCommon.cpp",
    "namespace AudioCommon\n{",
    "namespace AudioCommon\n{\nclass KernelBridgeSoundStream final : public SoundStream\n{\npublic:\n  bool Init() override { return true; }\n  bool SetRunning(bool running) override\n  {\n    if (running)\n    {\n      if (m_running.exchange(true))\n        return true;\n      m_stop.store(false);\n      m_thread = std::thread([this]() { Pump(); });\n    }\n    else\n    {\n      m_stop.store(true);\n      m_running.store(false);\n      if (m_thread.joinable())\n        m_thread.join();\n    }\n    return true;\n  }\n  ~KernelBridgeSoundStream() override { SetRunning(false); }\nprivate:\n  void Pump()\n  {\n    constexpr unsigned int kFrames = 480;\n    std::vector<int16_t> buf(kFrames * 2, 0);\n    const unsigned int rate = m_mixer && m_mixer->GetSampleRate() > 0 ? m_mixer->GetSampleRate() : 48000u;\n    const auto period = std::chrono::microseconds((1000000ULL * kFrames) / rate);\n    auto next_tick = std::chrono::steady_clock::now();\n    while (!m_stop.load())\n    {\n      if (m_mixer)\n        m_mixer->Mix(buf.data(), kFrames);\n      kp_dolphin_audio_push(buf.data(), kFrames);\n      next_tick += period;\n      const auto now = std::chrono::steady_clock::now();\n      if (next_tick > now)\n        std::this_thread::sleep_until(next_tick);\n      else if (now - next_tick > period * 4)\n        next_tick = now;\n    }\n  }\n  std::atomic<bool> m_running{false};\n  std::atomic<bool> m_stop{false};\n  std::thread m_thread;\n};",
)
patch(
    "Source/Core/AudioCommon/AudioCommon.cpp",
    "void InitSoundStream(Core::System& system)\n{\n  std::string backend = Config::Get(Config::MAIN_AUDIO_BACKEND);\n  std::unique_ptr<SoundStream> sound_stream = CreateSoundStreamForBackend(backend);",
    "void InitSoundStream(Core::System& system)\n{\n  std::string backend = Config::Get(Config::MAIN_AUDIO_BACKEND);\n  std::unique_ptr<SoundStream> sound_stream;\n  if (kp_dolphin_audio_is_registered())\n    sound_stream = std::make_unique<KernelBridgeSoundStream>();\n  else\n    sound_stream = CreateSoundStreamForBackend(backend);",
)

# 9. Core.cpp: per-field RetroAchievements tick on the CPU thread (KernelPlay rc_client).
patch(
    "Source/Core/Core/Core.cpp",
    "#include \"Core/AchievementManager.h\"\n",
    "#include \"Core/AchievementManager.h\"\n#include \"Common/KernelDolphinHooks.h\"\n",
)
patch(
    "Source/Core/Core/Core.cpp",
    "  AchievementManager::GetInstance().DoFrame();\n}",
    "  AchievementManager::GetInstance().DoFrame();\n  kp_dolphin_frame_tick();\n}",
)

# 10. Source/iOS/Library/CMakeLists.txt: include KernelDolphinAdapter.mm and export kp_create_emulator_core.
patch(
    "Source/iOS/Library/CMakeLists.txt",
    "add_library(dolphin SHARED\n  Host.mm\n  HostQueue.h\n  HostQueue.mm\n)",
    "add_library(dolphin SHARED\n  Host.mm\n  HostQueue.h\n  HostQueue.mm\n  KernelDolphinAdapter.mm\n  kernel_core_abi.h\n)\nfind_library(QUARTZCORE_LIBRARY QuartzCore REQUIRED)\nfind_library(UIKIT_LIBRARY UIKit REQUIRED)\ntarget_include_directories(dolphin PRIVATE\n  ${CMAKE_CURRENT_SOURCE_DIR}\n  ${CMAKE_SOURCE_DIR}/Source/Core\n)",
)
patch(
    "Source/iOS/Library/CMakeLists.txt",
    "target_link_libraries(dolphin\nPUBLIC\n  common\n  core\n  uicommon\n)",
    "target_link_libraries(dolphin\nPUBLIC\n  common\n  core\n  uicommon\n  discio\n  audiocommon\n  inputcommon\n  videocommon\n  videovulkan\n  ${QUARTZCORE_LIBRARY}\n  ${UIKIT_LIBRARY}\n  \"-framework Foundation\"\n  \"-framework CoreFoundation\"\n  \"-framework CoreGraphics\"\n  \"-framework Metal\"\n  \"-framework IOSurface\"\n  \"-framework GameController\"\n  \"-framework CoreHaptics\"\n  \"-framework AudioToolbox\"\n  \"-framework AVFoundation\"\n  \"-framework Security\"\n  iconv\n)",
)

print("patched Dolphin iOS sources cleanly")
PY

echo "=== Configuring OatmealDome/dolphin-ios (OS64, arm64, Vulkan/MoltenVK) ==="
BUILD="$SRC/build-ios-arm64"
cmake -S "$SRC" -B "$BUILD" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$SRC/Externals/ios-cmake/ios.toolchain.cmake" \
    -DPLATFORM=OS64 \
    -DDEPLOYMENT_TARGET=17.0 \
    -DENABLE_VISIBILITY=ON \
    -DENABLE_BITCODE=OFF \
    -DENABLE_ARC=ON \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS="-fPIC" \
    -DIOS=ON \
    -DENABLE_ANALYTICS=NO \
    -DUSE_SYSTEM_LIBS=OFF \
    -DENABLE_TESTS=OFF \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5

echo "=== Building target dolphin (KernelCoreDolphin) ==="
cmake --build "$BUILD" --target dolphin -j "$CPU_COUNT"

DYLIB="$(find "$BUILD" -name 'libdolphin*.dylib' -type f | head -n 1)"
if [ -z "$DYLIB" ]; then
    echo "ERROR: libdolphin dylib not produced" >&2
    exit 1
fi
echo "Built: $DYLIB"

if ! nm -gU "$DYLIB" | grep " _kp_create_emulator_core\$" >/dev/null; then
    echo "ERROR: _kp_create_emulator_core not exported in $DYLIB" >&2
    exit 1
fi
if ! nm -gU "$DYLIB" | grep " _kp_core_achievement_hooks\$" >/dev/null; then
    echo "ERROR: _kp_core_achievement_hooks not exported in $DYLIB" >&2
    exit 1
fi

echo "=== Packaging ${NAME}.framework ==="
rm -rf "$FW_DIR"
mkdir -p "$FW_DIR/dolphin-emu"
cp "$DYLIB" "$FW_DIR/$NAME"
chmod +x "$FW_DIR/$NAME"
strip -x "$FW_DIR/$NAME" || true
install_name_tool -id "@rpath/${NAME}.framework/${NAME}" "$FW_DIR/$NAME"

# Copy Dolphin Data/Sys (GameSettings, shaders, GC/Wii profiles; zero proprietary IPL/keys)
rsync -a --exclude 'Themes' --exclude 'Resources/Flag_*' --exclude '*.icns' \
    "$SRC/Data/Sys/" "$FW_DIR/dolphin-emu/Sys/"
test -d "$FW_DIR/dolphin-emu/Sys/GameSettings"
test -f "$FW_DIR/dolphin-emu/Sys/Profiles/GCPad/Touchscreen.ini"
test -f "$FW_DIR/dolphin-emu/Sys/Profiles/Wiimote/Touchscreen.ini"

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
	<string>4.2.0</string>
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
DEPS="$(otool -L "$FW_DIR/$NAME" | tail -n +2)"
echo "$DEPS" | sed 's/^/  otool: /'
if echo "$DEPS" | grep -qE "(/opt/homebrew|/usr/local|/Users/)"; then
    echo "ERROR: links against host-local libraries" >&2
    exit 1
fi
du -sh "$FW_DIR" "$FW_DIR/$NAME" "$FW_DIR/dolphin-emu/Sys"
