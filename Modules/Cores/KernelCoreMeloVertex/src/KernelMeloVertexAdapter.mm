// KernelPlay Phase 4D: KernelCoreMeloVertex.framework (Nintendo Switch via MeloVertex / Ryujinx NativeAOT).
//
// This thin ObjC++ shim implements the KernelPlay core ABI (kernel_core_abi.h) on top of the C exports
// of the MeloVertex NativeAOT dylib (MeloVertexRyujinx.framework). It also provides the RyujinxHelper
// C functions (alerts, software keyboard, callbacks) that MeloNX normally gets from a prebuilt
// iOS 18.2-only framework, so the core keeps the app's iOS 17 deployment target.
//
// Layout inside KernelPlay.app/Frameworks (flat, every framework signed individually):
//   KernelCoreMeloVertex.framework/KernelCoreMeloVertex   <- this shim (dlopen'ed by the host)
//   MeloVertexRyujinx.framework/MeloVertexRyujinx         <- NativeAOT Ryujinx.Headless.SDL2
//   SDL2.framework/SDL2, BreakpointJIT.framework/BreakpointJIT
//   MoltenVK.framework/MoltenVK                           <- shared Vulkan driver
//
// The ROM is never written to disk: the CSStreamVTable is registered under kpstream://game-<n>.<ext>
// and opened by Ryujinx's ProcessLoader through CloudCircularStorage (4 MB blocks, 12 MB RAM max).

#include "kernel_core_abi.h"

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <dlfcn.h>
#include <libgen.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>

#define KP_EXPORT extern "C" __attribute__((visibility("default")))

// MARK: - MeloVertex NativeAOT exports

namespace
{

struct MeloApi
{
  int32_t (*main_ryujinx_sdl)(int32_t, char**) = nullptr;
  void (*set_native_window)(void*) = nullptr;
  void (*initialize)(void) = nullptr;
  char* (*install_firmware)(const char*) = nullptr;
  char* (*installed_firmware_version)(void) = nullptr;
  void (*free_firmware_version)(char*) = nullptr;
  void (*pause_emulation)(uint8_t) = nullptr;
  void (*stop_emulation)(void) = nullptr;
  int32_t (*get_current_fps)(void) = nullptr;
  void* (*attach_gamepad)(const char*, void*) = nullptr;
  void (*detach_gamepad)(void*) = nullptr;
  void (*set_gamepad_button_state)(void*, int32_t, uint8_t) = nullptr;
  void (*set_gamepad_stick_axis)(void*, int32_t, float, float) = nullptr;
  int32_t (*register_stream)(const char*, const CSStreamVTable*) = nullptr;
  int32_t (*unregister_stream)(const char*) = nullptr;
  int32_t (*configure_native_paths)(const char*, const char*, const char*) = nullptr;
};

std::mutex g_api_mutex;
MeloApi g_api;
bool g_api_loaded = false;
bool g_runtime_initialized = false;
std::atomic<bool> g_session_active{false};
std::atomic<uint32_t> g_stream_counter{0};

// Stable address used as the NativeGamepad identity (Ryujinx formats it as "%llX").
uint8_t g_gamepad_token = 0;

std::string self_binary_path()
{
  Dl_info info{};
  if (dladdr(reinterpret_cast<const void*>(&self_binary_path), &info) == 0 || !info.dli_fname)
    return {};
  return info.dli_fname;
}

std::string parent_dir(const std::string& path)
{
  const size_t slash = path.find_last_of('/');
  return slash == std::string::npos ? std::string() : path.substr(0, slash);
}

bool file_exists(const std::string& path)
{
  struct stat st{};
  return !path.empty() && stat(path.c_str(), &st) == 0;
}

bool is_directory(const std::string& path)
{
  struct stat st{};
  return !path.empty() && stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

void make_dirs(const std::string& path)
{
  if (path.empty())
    return;
  [[NSFileManager defaultManager] createDirectoryAtPath:[NSString stringWithUTF8String:path.c_str()]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
}

// Directory holding every sibling framework (KernelPlay.app/Frameworks).
std::string frameworks_dir()
{
  // .../Frameworks/KernelCoreMeloVertex.framework/KernelCoreMeloVertex
  return parent_dir(parent_dir(self_binary_path()));
}

template <typename T>
bool bind_symbol(void* handle, const char* name, T& slot)
{
  slot = reinterpret_cast<T>(dlsym(handle, name));
  if (!slot)
    std::fprintf(stderr, "[KernelCoreMeloVertex] missing export %s\n", name);
  return slot != nullptr;
}

int32_t load_melo_api()
{
  std::lock_guard<std::mutex> lock(g_api_mutex);
  if (g_api_loaded)
    return 0;

  const std::string binary = frameworks_dir() + "/MeloVertexRyujinx.framework/MeloVertexRyujinx";
  void* handle = dlopen(binary.c_str(), RTLD_NOW | RTLD_LOCAL);
  if (!handle)
  {
    std::fprintf(stderr, "[KernelCoreMeloVertex] dlopen(%s) failed: %s\n", binary.c_str(), dlerror());
    return -10;
  }

  MeloApi api;
  bool ok = true;
  ok &= bind_symbol(handle, "main_ryujinx_sdl", api.main_ryujinx_sdl);
  ok &= bind_symbol(handle, "set_native_window", api.set_native_window);
  ok &= bind_symbol(handle, "initialize", api.initialize);
  ok &= bind_symbol(handle, "install_firmware", api.install_firmware);
  ok &= bind_symbol(handle, "installed_firmware_version", api.installed_firmware_version);
  ok &= bind_symbol(handle, "free_firmware_version", api.free_firmware_version);
  ok &= bind_symbol(handle, "pause_emulation", api.pause_emulation);
  ok &= bind_symbol(handle, "stop_emulation", api.stop_emulation);
  ok &= bind_symbol(handle, "get_current_fps", api.get_current_fps);
  ok &= bind_symbol(handle, "attach_gamepad", api.attach_gamepad);
  ok &= bind_symbol(handle, "detach_gamepad", api.detach_gamepad);
  ok &= bind_symbol(handle, "set_gamepad_button_state", api.set_gamepad_button_state);
  ok &= bind_symbol(handle, "set_gamepad_stick_axis", api.set_gamepad_stick_axis);
  ok &= bind_symbol(handle, "kp_melo_register_stream", api.register_stream);
  ok &= bind_symbol(handle, "kp_melo_unregister_stream", api.unregister_stream);
  ok &= bind_symbol(handle, "kp_melo_configure_native_paths", api.configure_native_paths);
  if (!ok)
    return -11;

  g_api = api;
  g_api_loaded = true;
  return 0;
}

std::string take_firmware_string(char* raw)
{
  if (!raw)
    return {};
  std::string value(raw);
  g_api.free_firmware_version(raw);
  return value;
}

std::string installed_firmware()
{
  return take_firmware_string(g_api.installed_firmware_version());
}

bool has_memory_entitlement()
{
  using CreateFn = void* (*)(CFAllocatorRef);
  using CopyFn = CFTypeRef (*)(void*, CFStringRef, CFErrorRef*);
  void* security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW | RTLD_LOCAL);
  if (!security)
    return false;
  auto create = reinterpret_cast<CreateFn>(dlsym(security, "SecTaskCreateFromSelf"));
  auto copy = reinterpret_cast<CopyFn>(dlsym(security, "SecTaskCopyValueForEntitlement"));
  if (!create || !copy)
    return false;
  void* task = create(kCFAllocatorDefault);
  if (!task)
    return false;
  CFTypeRef value = copy(task, CFSTR("com.apple.developer.kernel.increased-memory-limit"), nullptr);
  const bool granted = value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)value);
  if (value)
    CFRelease(value);
  CFRelease((CFTypeRef)task);
  return granted;
}

std::string device_model()
{
  struct utsname info{};
  uname(&info);
  return info.machine;
}

}  // namespace

// MARK: - RyujinxHelper replacement (resolved by KernelPlayExports' DllImport resolver)

namespace
{
std::mutex g_keyboard_mutex;
char* g_keyboard_input = nullptr;

UIViewController* top_view_controller()
{
  UIWindow* key_window = nil;
  for (UIScene* scene in [UIApplication sharedApplication].connectedScenes)
  {
    if (![scene isKindOfClass:[UIWindowScene class]])
      continue;
    for (UIWindow* window in ((UIWindowScene*)scene).windows)
    {
      if (window.isKeyWindow)
      {
        key_window = window;
        break;
      }
    }
    if (key_window)
      break;
  }
  UIViewController* top = key_window.rootViewController;
  while (top.presentedViewController)
    top = top.presentedViewController;
  return top;
}

void store_keyboard_input(NSString* text)
{
  std::lock_guard<std::mutex> lock(g_keyboard_mutex);
  std::free(g_keyboard_input);
  g_keyboard_input = strdup(text ? text.UTF8String : "");
}

NSString* ns_string(const char* value)
{
  return value ? ([NSString stringWithUTF8String:value] ?: @"") : @"";
}
}  // namespace

KP_EXPORT void showKeyboardAlert(const char* title, const char* message, const char* placeholder)
{
  NSString* ns_title = ns_string(title);
  NSString* ns_message = ns_string(message);
  NSString* ns_placeholder = ns_string(placeholder);
  dispatch_async(dispatch_get_main_queue(), ^{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:ns_title
                                                                   message:ns_message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField* field) {
      field.placeholder = ns_placeholder;
    }];
    __weak UIAlertController* weak_alert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction*) {
                                              store_keyboard_input(weak_alert.textFields.firstObject.text);
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction*) {
                                              store_keyboard_input(@"");
                                            }]];
    UIViewController* top = top_view_controller();
    if (top)
      [top presentViewController:alert animated:YES completion:nil];
    else
      store_keyboard_input(@"");
  });
}

// C# declares `bool showCancel` with default DllImport marshalling (4-byte Win32 BOOL).
KP_EXPORT void showAlert(const char* title, const char* message, int32_t show_cancel)
{
  NSString* ns_title = ns_string(title);
  NSString* ns_message = ns_string(message);
  const bool cancel = show_cancel != 0;
  dispatch_async(dispatch_get_main_queue(), ^{
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:ns_title
                                                                   message:ns_message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    if (cancel)
      [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [top_view_controller() presentViewController:alert animated:YES completion:nil];
  });
}

KP_EXPORT char* getKeyboardInput(void)
{
  std::lock_guard<std::mutex> lock(g_keyboard_mutex);
  return g_keyboard_input;
}

KP_EXPORT void clearKeyboardInput(void)
{
  std::lock_guard<std::mutex> lock(g_keyboard_mutex);
  std::free(g_keyboard_input);
  g_keyboard_input = nullptr;
}

KP_EXPORT void TriggerCallback(const char* identifier)
{
  if (!identifier)
    return;
  if (std::strcmp(identifier, "exit-emulation") == 0)
  {
    // Raised from inside the emulation thread; stop asynchronously so the guest call can return.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      if (g_api.stop_emulation)
        g_api.stop_emulation();
    });
  }
  else if (std::strcmp(identifier, "ran-first-frame") == 0)
  {
    std::fprintf(stderr, "[KernelCoreMeloVertex] first frame presented\n");
  }
}

KP_EXPORT void TriggerCallbackWithData(const char* identifier, void* data, size_t length)
{
  (void)identifier;
  (void)data;
  (void)length;
  // Rumble and PTC/shader-cache progress are not surfaced by the KernelPlay ABI yet.
}

// MARK: - Core instance

struct KPEmulatorCoreInstance
{
  KPCoreInitParams params{};
  std::string game_id;
  std::string rom_format;
  std::string saves_dir;
  std::string system_dir;
  std::string fallback_system_dir;
  std::string virtual_path;
  double resolution_scale = 1.0;

  std::atomic<void*> metal_layer{nullptr};
  std::atomic<bool> started{false};
  std::atomic<bool> paused{false};
  std::atomic<bool> stop_requested{false};
  std::atomic<bool> stream_registered{false};

  std::mutex finish_mutex;
  std::condition_variable finish_cv;
  bool emulation_finished = true;
  int32_t exit_code = 0;

  pthread_t emu_thread{};
  bool emu_thread_valid = false;
  std::thread input_thread;

  void* gamepad = nullptr;
  int16_t last_buttons[17]{};
  float last_axes[4]{};
};

namespace
{

// Positional mapping: libretro RetroPad id -> MeloNX NativeGamepad button id.
// NativeGamepad ids follow GameController naming (0 = bottom face button "A" on Xbox layout), so
// libretro B (bottom) -> 0, A (right) -> 1, Y (left) -> 2, X (top) -> 3. The default Ryujinx config
// then maps bottom/right positions to Switch B/A, matching a physical Switch Pro Controller.
struct ButtonRoute
{
  uint32_t retro_id;
  int32_t melo_id;
};

constexpr ButtonRoute kButtonRoutes[] = {
    {0, 0},    // B (bottom)   -> A slot (bottom)
    {8, 1},    // A (right)    -> B slot (right)
    {1, 2},    // Y (left)     -> X slot (left)
    {9, 3},    // X (top)      -> Y slot (top)
    {2, 4},    // SELECT       -> Back (Minus)
    {3, 6},    // START        -> Start (Plus)
    {14, 7},   // L3
    {15, 8},   // R3
    {10, 9},   // L
    {11, 10},  // R
    {4, 11},   // UP
    {5, 12},   // DOWN
    {6, 13},   // LEFT
    {7, 14},   // RIGHT
    {12, 15},  // L2 -> ZL
    {13, 16},  // R2 -> ZR
};

constexpr uint32_t kRetroDeviceJoypad = 1;
constexpr uint32_t kRetroDeviceAnalog = 5;

float normalize_axis(int16_t value)
{
  float v = static_cast<float>(value) / 32767.0f;
  if (v > 1.0f)
    v = 1.0f;
  if (v < -1.0f)
    v = -1.0f;
  return v;
}

void pump_inputs(KPEmulatorCoreInstance* inst)
{
  if (!inst->gamepad || !inst->params.on_input_state)
    return;

  if (inst->params.on_input_poll)
    inst->params.on_input_poll(inst->params.callback_context);

  void* ctx = inst->params.callback_context;
  for (const ButtonRoute& route : kButtonRoutes)
  {
    const int16_t pressed = inst->params.on_input_state(ctx, 0, kRetroDeviceJoypad, 0, route.retro_id) != 0 ? 1 : 0;
    if (pressed != inst->last_buttons[route.melo_id])
    {
      inst->last_buttons[route.melo_id] = pressed;
      g_api.set_gamepad_button_state(inst->gamepad, route.melo_id, static_cast<uint8_t>(pressed));
    }
  }

  // libretro analog: +Y is down. NativeGamepad (GameController convention): +Y is up.
  float axes[4];
  axes[0] = normalize_axis(inst->params.on_input_state(ctx, 0, kRetroDeviceAnalog, 0, 0));
  axes[1] = -normalize_axis(inst->params.on_input_state(ctx, 0, kRetroDeviceAnalog, 0, 1));
  axes[2] = normalize_axis(inst->params.on_input_state(ctx, 0, kRetroDeviceAnalog, 1, 0));
  axes[3] = -normalize_axis(inst->params.on_input_state(ctx, 0, kRetroDeviceAnalog, 1, 1));

  if (axes[0] != inst->last_axes[0] || axes[1] != inst->last_axes[1])
    g_api.set_gamepad_stick_axis(inst->gamepad, 1, axes[0], axes[1]);
  if (axes[2] != inst->last_axes[2] || axes[3] != inst->last_axes[3])
    g_api.set_gamepad_stick_axis(inst->gamepad, 2, axes[2], axes[3]);
  std::memcpy(inst->last_axes, axes, sizeof(axes));
}

void input_thread_main(KPEmulatorCoreInstance* inst)
{
  while (!inst->stop_requested.load())
  {
    if (inst->started.load() && !inst->paused.load())
      pump_inputs(inst);
    std::this_thread::sleep_for(std::chrono::milliseconds(8));  // ~120 Hz
  }
}

void copy_if_present(const std::string& from_dir, const std::string& to_dir, const char* name)
{
  if (from_dir.empty())
    return;
  const std::string src = from_dir + "/" + name;
  const std::string dst = to_dir + "/" + name;
  if (!file_exists(src))
    return;
  NSFileManager* fm = [NSFileManager defaultManager];
  NSString* ns_dst = [NSString stringWithUTF8String:dst.c_str()];
  [fm removeItemAtPath:ns_dst error:nil];
  NSError* error = nil;
  if (![fm copyItemAtPath:[NSString stringWithUTF8String:src.c_str()] toPath:ns_dst error:&error])
    std::fprintf(stderr, "[KernelCoreMeloVertex] copy %s failed: %s\n", name, error.localizedDescription.UTF8String);
}

// Firmware source in Documents/SystemFiles/switch: a firmware .zip if present, otherwise the
// directory itself (Ryujinx installs every *.nca it finds there).
std::string firmware_source(const std::string& dir)
{
  if (!is_directory(dir))
    return {};
  NSArray<NSString*>* entries =
      [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[NSString stringWithUTF8String:dir.c_str()] error:nil];
  bool has_nca = false;
  for (NSString* entry in entries)
  {
    NSString* ext = entry.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"zip"])
      return dir + "/" + entry.UTF8String;
    if ([ext isEqualToString:@"nca"])
      has_nca = true;
  }
  return has_nca ? dir : std::string();
}

int32_t ensure_firmware(KPEmulatorCoreInstance* inst)
{
  if (!installed_firmware().empty())
    return 0;

  std::string source = firmware_source(inst->system_dir);
  if (source.empty())
    source = firmware_source(inst->fallback_system_dir);
  if (source.empty())
  {
    std::fprintf(stderr, "[KernelCoreMeloVertex] no Switch firmware found in SystemFiles/switch\n");
    return -20;
  }

  const std::string result = take_firmware_string(g_api.install_firmware(source.c_str()));
  if (result.empty() || result.find("\xE2\x9C\x96") != std::string::npos)  // "✖" marks an error
  {
    std::fprintf(stderr, "[KernelCoreMeloVertex] firmware install failed: %s\n", result.c_str());
    return -21;
  }

  // install_firmware verifies synchronously and copies the NCAs on a background task.
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::minutes(5);
  while (std::chrono::steady_clock::now() < deadline)
  {
    if (inst->stop_requested.load())
      return -22;
    if (!installed_firmware().empty())
      return 0;
    std::this_thread::sleep_for(std::chrono::milliseconds(250));
  }
  std::fprintf(stderr, "[KernelCoreMeloVertex] firmware install timed out\n");
  return -23;
}

// Reads the layer size in points without hopping to the main thread (stop() may block it).
void layer_size_points(void* layer_ptr, int& width, int& height)
{
  CGSize size = CGSizeZero;
  if (layer_ptr)
    size = ((__bridge CALayer*)layer_ptr).bounds.size;
  if (size.width <= 0 || size.height <= 0)
    size = [UIScreen mainScreen].bounds.size;
  // Switch output is landscape.
  width = static_cast<int>(std::max(size.width, size.height));
  height = static_cast<int>(std::min(size.width, size.height));
}

std::vector<std::string> build_arguments(KPEmulatorCoreInstance* inst, const std::string& gamepad_id)
{
  int width = 0, height = 0;
  layer_size_points(inst->metal_layer.load(), width, height);

  NSString* language = [NSLocale preferredLanguages].firstObject.lowercaseString ?: @"en";
  const bool spanish = [language hasPrefix:@"es"];

  std::vector<std::string> args = {
      inst->virtual_path,
      "--graphics-backend", "Vulkan",
      "--memory-manager-mode", "HostMappedUnsafe",
      "--exclusive-fullscreen", "true",
      "--exclusive-fullscreen-width", std::to_string(width),
      "--exclusive-fullscreen-height", std::to_string(height),
      "--device-model", device_model(),
      "--device-display-name", "iPhone",
      "--system-language", spanish ? "Spanish" : "AmericanEnglish",
      "--system-region", spanish ? "Europe" : "USA",
      "--aspect-ratio", "Stretched",
      "--system-timezone", [NSTimeZone localTimeZone].name.UTF8String ?: "UTC",
      "--disable-docked-mode",
      "--ignore-missing-services",
      "--input-id-1", gamepad_id,
      "--controller-type-1", "ProController",
  };
  if (has_memory_entitlement())
    args.push_back("--has-memory-entitlement");
  if (inst->resolution_scale > 0.0 && inst->resolution_scale != 1.0)
  {
    args.push_back("--resolution-scale");
    args.push_back(std::to_string(inst->resolution_scale));
  }
  return args;
}

void finish_emulation(KPEmulatorCoreInstance* inst, int32_t code)
{
  {
    std::lock_guard<std::mutex> lock(inst->finish_mutex);
    inst->exit_code = code;
    inst->emulation_finished = true;
  }
  inst->finish_cv.notify_all();
}

void* emulation_thread_main(void* opaque)
{
  auto* inst = static_cast<KPEmulatorCoreInstance*>(opaque);
  pthread_setname_np("KernelCoreMeloVertex.emu");

  @autoreleasepool
  {
    int32_t rc = ensure_firmware(inst);
    if (rc != 0 || inst->stop_requested.load())
    {
      finish_emulation(inst, rc != 0 ? rc : -24);
      return nullptr;
    }

    char gamepad_id[32];
    std::snprintf(gamepad_id, sizeof(gamepad_id), "%llX",
                  static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(&g_gamepad_token)));
    inst->gamepad = g_api.attach_gamepad("KernelPlay Virtual Controller", &g_gamepad_token);

    void* layer = inst->metal_layer.load();
    if (layer)
      g_api.set_native_window(layer);

    if (inst->params.on_av_info)
      inst->params.on_av_info(inst->params.callback_context, 60.0, 48000.0, 1280, 720, 16.0 / 9.0);

    std::vector<std::string> args = build_arguments(inst, gamepad_id);
    std::vector<char*> argv;
    argv.reserve(args.size() + 1);
    for (std::string& arg : args)
      argv.push_back(arg.data());
    argv.push_back(nullptr);

    inst->started.store(true);
    rc = g_api.main_ryujinx_sdl(static_cast<int32_t>(args.size()), argv.data());
    inst->started.store(false);

    if (inst->gamepad)
    {
      g_api.detach_gamepad(&g_gamepad_token);
      inst->gamepad = nullptr;
    }

    finish_emulation(inst, rc);
  }
  return nullptr;
}

int32_t prepare_data_root(KPEmulatorCoreInstance* inst, std::string& root)
{
  // Documents/Saves/switch/<gameId> -> Documents/Saves/switch/RyujinxData (shared by all titles:
  // keys, installed firmware, bis/user/save).
  const std::string saves_parent = parent_dir(inst->saves_dir);
  root = (saves_parent.empty() ? inst->saves_dir : saves_parent) + "/RyujinxData";
  make_dirs(root + "/system");
  make_dirs(inst->saves_dir);

  for (const char* key_file : {"prod.keys", "title.keys"})
  {
    copy_if_present(inst->fallback_system_dir, root + "/system", key_file);
    copy_if_present(inst->system_dir, root + "/system", key_file);  // SystemFiles wins
  }

  if (!file_exists(root + "/system/prod.keys"))
  {
    std::fprintf(stderr, "[KernelCoreMeloVertex] prod.keys not found in SystemFiles/switch\n");
    return -30;
  }
  return 0;
}

// MARK: - ABI vtable

int32_t melo_attach_metal_layer(KPEmulatorCoreHandle handle, void* metal_layer)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst)
    return -1;
  inst->metal_layer.store(metal_layer);
  if (inst->started.load() && metal_layer && g_api.set_native_window)
    g_api.set_native_window(metal_layer);
  return 0;
}

int32_t melo_start(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst)
    return -1;
  if (g_session_active.exchange(true))
  {
    std::fprintf(stderr, "[KernelCoreMeloVertex] another Switch session is still running\n");
    return -2;
  }

  int32_t rc = load_melo_api();
  if (rc != 0)
  {
    g_session_active.store(false);
    return rc;
  }

  std::string root;
  rc = prepare_data_root(inst, root);
  if (rc != 0)
  {
    g_session_active.store(false);
    return rc;
  }
  setenv("KP_MELO_ROOT", root.c_str(), 1);

  const std::string fw_dir = frameworks_dir();
  const std::string helper = self_binary_path();
  const std::string moltenvk = fw_dir + "/MoltenVK.framework/MoltenVK";
  if (g_api.configure_native_paths(fw_dir.c_str(), helper.c_str(), moltenvk.c_str()) != 0)
  {
    g_session_active.store(false);
    return -31;
  }

  if (g_api.register_stream(inst->virtual_path.c_str(), &inst->params.rom_stream) != 0)
  {
    g_session_active.store(false);
    return -32;
  }
  inst->stream_registered.store(true);

  {
    std::lock_guard<std::mutex> lock(g_api_mutex);
    if (!g_runtime_initialized)
    {
      g_api.initialize();  // AppDataManager (KP_MELO_ROOT), VFS + keys, content & account managers
      g_runtime_initialized = true;
    }
  }

  inst->stop_requested.store(false);
  inst->paused.store(false);
  {
    std::lock_guard<std::mutex> lock(inst->finish_mutex);
    inst->emulation_finished = false;
    inst->exit_code = 0;
  }

  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, 16u * 1024u * 1024u);
  const int err = pthread_create(&inst->emu_thread, &attr, &emulation_thread_main, inst);
  pthread_attr_destroy(&attr);
  if (err != 0)
  {
    g_api.unregister_stream(inst->virtual_path.c_str());
    inst->stream_registered.store(false);
    {
      std::lock_guard<std::mutex> lock(inst->finish_mutex);
      inst->emulation_finished = true;
    }
    g_session_active.store(false);
    return -33;
  }
  inst->emu_thread_valid = true;
  inst->input_thread = std::thread(&input_thread_main, inst);
  return 0;
}

void melo_pause(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load())
    return;
  inst->paused.store(true);
  g_api.pause_emulation(1);
}

void melo_resume(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load())
    return;
  inst->paused.store(false);
  g_api.pause_emulation(0);
}

// Returns true when the emulation thread finished (safe to free the instance).
bool stop_and_join(KPEmulatorCoreInstance* inst)
{
  inst->stop_requested.store(true);

  bool finished = true;
  if (inst->emu_thread_valid)
  {
    if (inst->paused.exchange(false))
      g_api.pause_emulation(0);
    if (g_api.stop_emulation)
      g_api.stop_emulation();

    std::unique_lock<std::mutex> lock(inst->finish_mutex);
    finished = inst->finish_cv.wait_for(lock, std::chrono::seconds(15), [inst] { return inst->emulation_finished; });
    lock.unlock();

    if (finished)
      pthread_join(inst->emu_thread, nullptr);
    else
      pthread_detach(inst->emu_thread);
    inst->emu_thread_valid = false;
  }

  if (inst->input_thread.joinable())
    inst->input_thread.join();

  if (inst->stream_registered.exchange(false) && finished)
    g_api.unregister_stream(inst->virtual_path.c_str());

  if (finished)
    g_session_active.store(false);
  return finished;
}

void melo_stop(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (inst)
    stop_and_join(inst);
}

void melo_destroy(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst)
    return;
  if (!stop_and_join(inst))
  {
    // The NativeAOT runtime still references this instance (stream vtable, input routes): leak it
    // rather than free memory a live thread may touch. canUnloadCleanly is false for this core.
    std::fprintf(stderr, "[KernelCoreMeloVertex] emulation thread did not exit; leaking instance\n");
    return;
  }
  delete inst;
}

int32_t melo_save_state(KPEmulatorCoreHandle, const char*)
{
  return -1;  // Ryujinx has no savestates; games save to bis/user/save.
}

int32_t melo_load_state(KPEmulatorCoreHandle, const char*)
{
  return -1;
}

int32_t melo_save_sram(KPEmulatorCoreHandle)
{
  return 0;  // Save data is committed by the guest through the Horizon FS service.
}

double melo_get_current_fps(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load() || !g_api.get_current_fps)
    return 0.0;
  return static_cast<double>(g_api.get_current_fps());
}

void melo_set_core_option(KPEmulatorCoreHandle handle, const char* key, const char* value)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !key || !value)
    return;
  if (std::strcmp(key, "resolution_scale") == 0)
    inst->resolution_scale = std::atof(value);  // applied on next start
}

std::string lowercase(std::string value)
{
  for (char& c : value)
    c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return value;
}

}  // namespace

KP_EXPORT int32_t kp_create_emulator_core(const KPCoreInitParams* params, KPEmulatorCoreVTable* out_vtable)
{
  if (!params || !out_vtable)
    return -1;
  if (params->abi_version != KERNEL_CORE_ABI_VERSION)
    return -2;
  if (!params->rom_stream.read || !params->rom_stream.get_size)
    return -3;

  auto* inst = new KPEmulatorCoreInstance();
  inst->params = *params;
  inst->game_id = params->game_id ? params->game_id : "game";
  inst->rom_format = lowercase(params->rom_format ? params->rom_format : "xci");
  if (inst->rom_format != "xci" && inst->rom_format != "nsp" && inst->rom_format != "nca")
    inst->rom_format = "xci";
  inst->saves_dir = params->saves_dir ? params->saves_dir : "";
  inst->system_dir = params->system_files_dir ? params->system_files_dir : "";
  inst->fallback_system_dir = params->fallback_system_dir ? params->fallback_system_dir : "";
  inst->resolution_scale = params->resolution_scale > 0.0 ? params->resolution_scale : 1.0;
  inst->metal_layer.store(params->metal_layer);

  // Program.cs scans the game path for "0x<hex>" title ids, so keep the virtual name free of hex
  // prefixes: kpstream://game-<n>.<ext>.
  inst->virtual_path = "kpstream://game-" + std::to_string(g_stream_counter.fetch_add(1) + 1) + "." + inst->rom_format;

  std::memset(out_vtable, 0, sizeof(*out_vtable));
  out_vtable->instance = reinterpret_cast<KPEmulatorCoreHandle>(inst);
  out_vtable->attach_metal_layer = &melo_attach_metal_layer;
  out_vtable->start = &melo_start;
  out_vtable->pause = &melo_pause;
  out_vtable->resume = &melo_resume;
  out_vtable->stop = &melo_stop;
  out_vtable->destroy = &melo_destroy;
  out_vtable->save_state = &melo_save_state;
  out_vtable->load_state = &melo_load_state;
  out_vtable->save_sram = &melo_save_sram;
  out_vtable->get_current_fps = &melo_get_current_fps;
  out_vtable->set_core_option = &melo_set_core_option;
  return 0;
}
