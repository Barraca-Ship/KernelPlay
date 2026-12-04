#include "kernel_core_abi.h"
#include "kernel_core_achievements.h"
#include "libretro.h"
#include "Common/KernelDolphinHooks.h"

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <math.h>
#include <sys/utsname.h>
#include <unistd.h>

#include "AudioCommon/AudioCommon.h"

#include "Common/CommonTypes.h"
#include "Common/Config/Config.h"
#include "Common/FileUtil.h"
#include "Common/IniFile.h"
#include "Common/MemoryUtil.h"
#include "Common/MsgHandler.h"
#include "Common/WindowSystemInfo.h"

#include "Core/Boot/Boot.h"
#include "Core/BootManager.h"
#include "Core/Config/GraphicsSettings.h"
#include "Core/Config/MainSettings.h"
#include "Core/Config/UISettings.h"
#include "Core/Config/WiimoteSettings.h"
#include "Core/Core.h"
#include "Core/DolphinAnalytics.h"
#include "Core/HW/GCPad.h"
#include "Core/HW/Memmap.h"
#include "Core/HW/SI/SI_Device.h"
#include "Core/HW/Wiimote.h"
#include "Core/HW/WiimoteEmu/WiimoteEmu.h"
#include "Core/PowerPC/PowerPC.h"
#include "Core/State.h"
#include "Core/System.h"

#include "InputCommon/ControllerEmu/ControlGroup/Attachments.h"
#include "InputCommon/ControllerEmu/ControllerEmu.h"
#include "InputCommon/ControllerInterface/ControllerInterface.h"
#include "InputCommon/ControllerInterface/iOS/ButtonType.h"
#include "InputCommon/ControllerInterface/iOS/StateManager.h"
#include "InputCommon/InputConfig.h"

#include "UICommon/UICommon.h"

#include "VideoCommon/PerformanceMetrics.h"
#include "VideoCommon/Present.h"
#include "VideoCommon/VideoBackendBase.h"
#include "VideoCommon/VideoConfig.h"

#include "HostQueue.h"

#define CS_OPS_STATUS 0
#define CS_DEBUGGED 0x10000000
extern "C" int csops(pid_t pid, unsigned int ops, void* useraddr, size_t usersize);

namespace
{

// Minimal subset of libretro.h constants so KernelCoreDolphin has zero dependency on libretro.h
constexpr uint32_t KP_DEVICE_JOYPAD = 1;
constexpr uint32_t KP_DEVICE_ANALOG = 5;
constexpr uint32_t KP_DEVICE_POINTER = 6;

constexpr uint32_t KP_JOYPAD_B = 0;
constexpr uint32_t KP_JOYPAD_Y = 1;
constexpr uint32_t KP_JOYPAD_SELECT = 2;
constexpr uint32_t KP_JOYPAD_START = 3;
constexpr uint32_t KP_JOYPAD_UP = 4;
constexpr uint32_t KP_JOYPAD_DOWN = 5;
constexpr uint32_t KP_JOYPAD_LEFT = 6;
constexpr uint32_t KP_JOYPAD_RIGHT = 7;
constexpr uint32_t KP_JOYPAD_A = 8;
constexpr uint32_t KP_JOYPAD_X = 9;
constexpr uint32_t KP_JOYPAD_L = 10;
constexpr uint32_t KP_JOYPAD_R = 11;
constexpr uint32_t KP_JOYPAD_L2 = 12;
constexpr uint32_t KP_JOYPAD_R2 = 13;
constexpr uint32_t KP_JOYPAD_R3 = 15;
constexpr uint32_t KP_JOYPAD_MASK = 256;

constexpr uint32_t KP_ANALOG_LEFT = 0;
constexpr uint32_t KP_ANALOG_RIGHT = 1;
constexpr uint32_t KP_ANALOG_X = 0;
constexpr uint32_t KP_ANALOG_Y = 1;

constexpr uint32_t KP_POINTER_X = 0;
constexpr uint32_t KP_POINTER_Y = 1;
constexpr uint32_t KP_POINTER_PRESSED = 2;

enum class ActiveDolphinLayout
{
  GameCube,
  WiimoteNunchuk,
  Classic,
};

bool dolphin_host_msg_alert(const char*, const char*, bool, Common::MsgType)
{
  return true;
}

bool probe_jit_active()
{
#if TARGET_OS_SIMULATOR
  return false;
#else
  uint32_t flags = 0;
  if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0)
    return false;
  return (flags & CS_DEBUGGED) != 0;
#endif
}

bool probe_device_uses_txm()
{
  struct utsname sys_info{};
  if (uname(&sys_info) != 0)
    return false;

  NSString* identifier = [NSString stringWithCString:sys_info.machine encoding:NSUTF8StringEncoding];
  if (!identifier)
    return false;

  if (@available(iOS 27.0, *))
  {
    return ![identifier isEqualToString:@"iPad8,11"] &&
           ![identifier isEqualToString:@"iPad8,12"];
  }

  if (@available(iOS 26.0, *))
  {
    NSString* prefix = [identifier hasPrefix:@"iPad"] ? @"iPad" : @"iPhone";
    if (![identifier hasPrefix:prefix])
      return false;

    NSString* numbers = [identifier substringFromIndex:prefix.length];
    NSArray<NSString*>* parts = [numbers componentsSeparatedByString:@","];
    if (parts.count != 2)
      return false;

    const double divisor = pow(10.0, parts[1].length);
    const double version = parts[0].doubleValue + (parts[1].doubleValue / divisor);
    return version >= ([identifier hasPrefix:@"iPad"] ? 14.5 : 14.2);
  }

  return false;
}

void import_touchscreen_profile(InputConfig* config)
{
  if (!config || config->GetControllerCount() == 0)
    return;

  ControllerEmu::EmulatedController* controller = config->GetController(0);
  if (!controller)
    return;

  const std::string built_in_path = config->GetSysProfileDirectoryPath() + "Touchscreen.ini";
  Common::IniFile ini_file;
  if (!ini_file.Load(built_in_path))
    return;

  controller->LoadConfig(ini_file.GetOrCreateSection("Profile"));
  controller->UpdateReferences(g_controller_interface);
  config->SaveConfig();
}

float normalize_axis(int16_t raw)
{
  if (raw == 0)
    return 0.0f;
  const float f = std::clamp(static_cast<float>(raw) / 32767.0f, -1.0f, 1.0f);
  return std::fabs(f) < 0.06f ? 0.0f : f;
}

float normalize_pointer(int16_t raw)
{
  return std::clamp(static_cast<float>(raw) / 32767.0f, -1.0f, 1.0f);
}

void set_wiimote_extension(WiimoteEmu::ExtensionNumber ext)
{
  InputConfig* cfg = Wiimote::GetConfig();
  if (!cfg || cfg->GetControllerCount() == 0)
    return;
  auto* wm = static_cast<WiimoteEmu::Wiimote*>(cfg->GetController(0));
  if (!wm)
    return;
  auto* group = static_cast<ControllerEmu::Attachments*>(
      wm->GetWiimoteGroup(WiimoteEmu::WiimoteGroup::Attachments));
  if (group)
  {
    group->SetSelectedAttachment(static_cast<u32>(ext));
    cfg->SaveConfig();
  }
}

void clear_touchscreen_states()
{
  using namespace ciface::iOS;
  StateManager* sm = StateManager::GetInstance();
  if (!sm)
    return;

  const ButtonType gc_buttons[] = {
      BUTTON_A, BUTTON_B, BUTTON_START, BUTTON_X, BUTTON_Y, BUTTON_Z,
      BUTTON_UP, BUTTON_DOWN, BUTTON_LEFT, BUTTON_RIGHT,
  };
  for (ButtonType b : gc_buttons)
    sm->SetButtonPressed(0, b, false);
  const ButtonType gc_axes[] = {
      STICK_MAIN_LEFT, STICK_MAIN_RIGHT, STICK_MAIN_UP, STICK_MAIN_DOWN,
      STICK_C_LEFT, STICK_C_RIGHT, STICK_C_UP, STICK_C_DOWN, TRIGGER_L, TRIGGER_R,
  };
  for (ButtonType a : gc_axes)
    sm->SetAxisValue(0, a, 0.0f);

  const ButtonType wii_buttons[] = {
      WIIMOTE_BUTTON_A, WIIMOTE_BUTTON_B, WIIMOTE_BUTTON_MINUS, WIIMOTE_BUTTON_PLUS,
      WIIMOTE_BUTTON_HOME, WIIMOTE_BUTTON_1, WIIMOTE_BUTTON_2, WIIMOTE_UP, WIIMOTE_DOWN,
      WIIMOTE_LEFT, WIIMOTE_RIGHT, WIIMOTE_IR_HIDE, WIIMOTE_SHAKE_X, WIIMOTE_SHAKE_Y,
      WIIMOTE_SHAKE_Z, NUNCHUK_BUTTON_C, NUNCHUK_BUTTON_Z, CLASSIC_BUTTON_A, CLASSIC_BUTTON_B,
      CLASSIC_BUTTON_X, CLASSIC_BUTTON_Y, CLASSIC_BUTTON_MINUS, CLASSIC_BUTTON_PLUS,
      CLASSIC_BUTTON_HOME, CLASSIC_BUTTON_ZL, CLASSIC_BUTTON_ZR, CLASSIC_DPAD_UP,
      CLASSIC_DPAD_DOWN, CLASSIC_DPAD_LEFT, CLASSIC_DPAD_RIGHT,
  };
  for (ButtonType b : wii_buttons)
    sm->SetButtonPressed(4, b, false);
  const ButtonType wii_axes[] = {
      WIIMOTE_IR_LEFT, WIIMOTE_IR_RIGHT, WIIMOTE_IR_UP, WIIMOTE_IR_DOWN,
      NUNCHUK_STICK_LEFT, NUNCHUK_STICK_RIGHT, NUNCHUK_STICK_UP, NUNCHUK_STICK_DOWN,
      CLASSIC_STICK_LEFT_LEFT, CLASSIC_STICK_LEFT_RIGHT, CLASSIC_STICK_LEFT_UP,
      CLASSIC_STICK_LEFT_DOWN, CLASSIC_STICK_RIGHT_LEFT, CLASSIC_STICK_RIGHT_RIGHT,
      CLASSIC_STICK_RIGHT_UP, CLASSIC_STICK_RIGHT_DOWN, CLASSIC_TRIGGER_L, CLASSIC_TRIGGER_R,
  };
  for (ButtonType a : wii_axes)
    sm->SetAxisValue(4, a, 0.0f);
}

std::string first_existing_dir(std::initializer_list<std::string> candidates)
{
  namespace fs = std::filesystem;
  for (const auto& c : candidates)
  {
    if (c.empty())
      continue;
    std::error_code ec;
    if (fs::exists(fs::path(c), ec) && fs::is_directory(fs::path(c), ec))
      return c;
  }
  return {};
}

}  // namespace

struct KPEmulatorCoreInstance
{
  KPCoreInitParams params{};
  std::string game_id;
  std::string rom_format;
  std::string saves_dir;
  std::string system_dir;
  std::string fallback_system_dir;
  std::string shader_dir;
  std::string virtual_path;

  bool is_wii = false;
  std::atomic<bool> started{false};
  std::atomic<bool> paused{false};
  std::atomic<bool> stop_requested{false};
  std::atomic<ActiveDolphinLayout> layout{ActiveDolphinLayout::GameCube};

  std::mutex lifecycle_mutex;
  std::thread input_thread;
};

namespace
{

void pump_dolphin_inputs(KPEmulatorCoreInstance* inst)
{
  if (!inst || !inst->params.on_input_poll || !inst->params.on_input_state)
    return;

  inst->params.on_input_poll(inst->params.callback_context);

  const auto poll_state = [inst](uint32_t device, uint32_t index, uint32_t id) -> int16_t {
    return inst->params.on_input_state(inst->params.callback_context, 0, device, index, id);
  };

  const uint16_t mask = static_cast<uint16_t>(poll_state(KP_DEVICE_JOYPAD, 0, KP_JOYPAD_MASK));
  const auto btn = [mask, &poll_state](uint32_t id) -> bool {
    if (id < 16)
      return (mask & (1u << id)) != 0 || poll_state(KP_DEVICE_JOYPAD, 0, id) != 0;
    return poll_state(KP_DEVICE_JOYPAD, 0, id) != 0;
  };

  const float lx = normalize_axis(poll_state(KP_DEVICE_ANALOG, KP_ANALOG_LEFT, KP_ANALOG_X));
  const float ly = normalize_axis(poll_state(KP_DEVICE_ANALOG, KP_ANALOG_LEFT, KP_ANALOG_Y));
  const float rx = normalize_axis(poll_state(KP_DEVICE_ANALOG, KP_ANALOG_RIGHT, KP_ANALOG_X));
  const float ry = normalize_axis(poll_state(KP_DEVICE_ANALOG, KP_ANALOG_RIGHT, KP_ANALOG_Y));

  using namespace ciface::iOS;
  StateManager* sm = StateManager::GetInstance();
  if (!sm)
    return;

  const ActiveDolphinLayout current_layout = inst->layout.load();

  if (!inst->is_wii || current_layout == ActiveDolphinLayout::GameCube)
  {
    // GC controller on port 0 (`iOS/0/Touchscreen`):
    // Matches TouchControllerOverlay & ControllerInputManager bindings:
    // A=A, B=B, X=X, Y=Y, L=L2, R=R2, Z=R1, START=START.
    sm->SetButtonPressed(0, BUTTON_A, btn(KP_JOYPAD_A));
    sm->SetButtonPressed(0, BUTTON_B, btn(KP_JOYPAD_B));
    sm->SetButtonPressed(0, BUTTON_X, btn(KP_JOYPAD_X));
    sm->SetButtonPressed(0, BUTTON_Y, btn(KP_JOYPAD_Y));
    sm->SetButtonPressed(0, BUTTON_Z, btn(KP_JOYPAD_R));
    sm->SetButtonPressed(0, BUTTON_START, btn(KP_JOYPAD_START));
    sm->SetButtonPressed(0, BUTTON_UP, btn(KP_JOYPAD_UP));
    sm->SetButtonPressed(0, BUTTON_DOWN, btn(KP_JOYPAD_DOWN));
    sm->SetButtonPressed(0, BUTTON_LEFT, btn(KP_JOYPAD_LEFT));
    sm->SetButtonPressed(0, BUTTON_RIGHT, btn(KP_JOYPAD_RIGHT));

    sm->SetAxisValue(0, STICK_MAIN_LEFT, lx < 0.0f ? lx : 0.0f);
    sm->SetAxisValue(0, STICK_MAIN_RIGHT, lx > 0.0f ? lx : 0.0f);
    sm->SetAxisValue(0, STICK_MAIN_UP, ly < 0.0f ? ly : 0.0f);
    sm->SetAxisValue(0, STICK_MAIN_DOWN, ly > 0.0f ? ly : 0.0f);

    sm->SetAxisValue(0, STICK_C_LEFT, rx < 0.0f ? rx : 0.0f);
    sm->SetAxisValue(0, STICK_C_RIGHT, rx > 0.0f ? rx : 0.0f);
    sm->SetAxisValue(0, STICK_C_UP, ry < 0.0f ? ry : 0.0f);
    sm->SetAxisValue(0, STICK_C_DOWN, ry > 0.0f ? ry : 0.0f);

    sm->SetAxisValue(0, TRIGGER_L, btn(KP_JOYPAD_L2) ? 1.0f : 0.0f);
    sm->SetAxisValue(0, TRIGGER_R, btn(KP_JOYPAD_R2) ? 1.0f : 0.0f);
    return;
  }

  if (current_layout == ActiveDolphinLayout::WiimoteNunchuk)
  {
    // Wiimote + Nunchuk on Wiimote 1 (`iOS/4/Touchscreen`):
    // A=A, B=B, C=X, Z=Y, -=L1, +=R1, 1=START, 2=SELECT, Home=R3, Shake=R2.
    sm->SetButtonPressed(4, WIIMOTE_BUTTON_A, btn(KP_JOYPAD_A));
    sm->SetButtonPressed(4, WIIMOTE_BUTTON_B, btn(KP_JOYPAD_B));
    sm->SetButtonPressed(4, WIIMOTE_BUTTON_MINUS, btn(KP_JOYPAD_L));
    sm->SetButtonPressed(4, WIIMOTE_BUTTON_PLUS, btn(KP_JOYPAD_R));
    sm->SetButtonPressed(4, WIIMOTE_BUTTON_HOME, btn(KP_JOYPAD_R3));
    sm->SetButtonPressed(4, WIIMOTE_BUTTON_1, btn(KP_JOYPAD_START));
    sm->SetButtonPressed(4, WIIMOTE_BUTTON_2, btn(KP_JOYPAD_SELECT));
    sm->SetButtonPressed(4, WIIMOTE_UP, btn(KP_JOYPAD_UP));
    sm->SetButtonPressed(4, WIIMOTE_DOWN, btn(KP_JOYPAD_DOWN));
    sm->SetButtonPressed(4, WIIMOTE_LEFT, btn(KP_JOYPAD_LEFT));
    sm->SetButtonPressed(4, WIIMOTE_RIGHT, btn(KP_JOYPAD_RIGHT));

    const bool shake = btn(KP_JOYPAD_R2);
    sm->SetButtonPressed(4, WIIMOTE_SHAKE_X, shake);
    sm->SetButtonPressed(4, WIIMOTE_SHAKE_Y, shake);
    sm->SetButtonPressed(4, WIIMOTE_SHAKE_Z, shake);

    sm->SetButtonPressed(4, NUNCHUK_BUTTON_C, btn(KP_JOYPAD_X));
    sm->SetButtonPressed(4, NUNCHUK_BUTTON_Z, btn(KP_JOYPAD_Y));
    sm->SetAxisValue(4, NUNCHUK_STICK_LEFT, lx < 0.0f ? lx : 0.0f);
    sm->SetAxisValue(4, NUNCHUK_STICK_RIGHT, lx > 0.0f ? lx : 0.0f);
    sm->SetAxisValue(4, NUNCHUK_STICK_UP, ly < 0.0f ? ly : 0.0f);
    sm->SetAxisValue(4, NUNCHUK_STICK_DOWN, ly > 0.0f ? ly : 0.0f);

    // Touchscreen Wii IR pointer (`RETRO_DEVICE_POINTER`) with Right Stick fallback.
    const bool ptr_pressed = poll_state(KP_DEVICE_POINTER, 0, KP_POINTER_PRESSED) != 0;
    float ir_x = 0.0f;
    float ir_y = 0.0f;
    bool ir_hide = false;
    if (ptr_pressed)
    {
      ir_x = normalize_pointer(poll_state(KP_DEVICE_POINTER, 0, KP_POINTER_X));
      ir_y = normalize_pointer(poll_state(KP_DEVICE_POINTER, 0, KP_POINTER_Y));
    }
    else if (std::fabs(rx) > 0.01f || std::fabs(ry) > 0.01f)
    {
      ir_x = rx;
      ir_y = ry;
    }
    else
    {
      ir_hide = true;
    }

    sm->SetButtonPressed(4, WIIMOTE_IR_HIDE, ir_hide);
    sm->SetAxisValue(4, WIIMOTE_IR_LEFT, ir_x < 0.0f ? ir_x : 0.0f);
    sm->SetAxisValue(4, WIIMOTE_IR_RIGHT, ir_x > 0.0f ? ir_x : 0.0f);
    sm->SetAxisValue(4, WIIMOTE_IR_UP, ir_y < 0.0f ? ir_y : 0.0f);
    sm->SetAxisValue(4, WIIMOTE_IR_DOWN, ir_y > 0.0f ? ir_y : 0.0f);
    return;
  }

  // Wii Classic Controller (`iOS/4/Touchscreen`):
  // A/B/X/Y, L=L2, R=R2, ZL=L1, ZR=R1, +=START, -=SELECT, Home=R3.
  sm->SetButtonPressed(4, CLASSIC_BUTTON_A, btn(KP_JOYPAD_A));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_B, btn(KP_JOYPAD_B));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_X, btn(KP_JOYPAD_X));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_Y, btn(KP_JOYPAD_Y));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_MINUS, btn(KP_JOYPAD_SELECT));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_PLUS, btn(KP_JOYPAD_START));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_HOME, btn(KP_JOYPAD_R3));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_ZL, btn(KP_JOYPAD_L));
  sm->SetButtonPressed(4, CLASSIC_BUTTON_ZR, btn(KP_JOYPAD_R));
  sm->SetButtonPressed(4, CLASSIC_DPAD_UP, btn(KP_JOYPAD_UP));
  sm->SetButtonPressed(4, CLASSIC_DPAD_DOWN, btn(KP_JOYPAD_DOWN));
  sm->SetButtonPressed(4, CLASSIC_DPAD_LEFT, btn(KP_JOYPAD_LEFT));
  sm->SetButtonPressed(4, CLASSIC_DPAD_RIGHT, btn(KP_JOYPAD_RIGHT));

  sm->SetAxisValue(4, CLASSIC_STICK_LEFT_LEFT, lx < 0.0f ? lx : 0.0f);
  sm->SetAxisValue(4, CLASSIC_STICK_LEFT_RIGHT, lx > 0.0f ? lx : 0.0f);
  sm->SetAxisValue(4, CLASSIC_STICK_LEFT_UP, ly < 0.0f ? ly : 0.0f);
  sm->SetAxisValue(4, CLASSIC_STICK_LEFT_DOWN, ly > 0.0f ? ly : 0.0f);

  sm->SetAxisValue(4, CLASSIC_STICK_RIGHT_LEFT, rx < 0.0f ? rx : 0.0f);
  sm->SetAxisValue(4, CLASSIC_STICK_RIGHT_RIGHT, rx > 0.0f ? rx : 0.0f);
  sm->SetAxisValue(4, CLASSIC_STICK_RIGHT_UP, ry < 0.0f ? ry : 0.0f);
  sm->SetAxisValue(4, CLASSIC_STICK_RIGHT_DOWN, ry > 0.0f ? ry : 0.0f);

  sm->SetAxisValue(4, CLASSIC_TRIGGER_L, btn(KP_JOYPAD_L2) ? 1.0f : 0.0f);
  sm->SetAxisValue(4, CLASSIC_TRIGGER_R, btn(KP_JOYPAD_R2) ? 1.0f : 0.0f);
}

void input_thread_main(KPEmulatorCoreInstance* inst)
{
  while (!inst->stop_requested.load())
  {
    if (!inst->paused.load() && inst->started.load())
    {
      pump_dolphin_inputs(inst);
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(8)); // 125 Hz input & IR tracking
  }
}

size_t bridge_audio_push(void* ctx, const int16_t* stereo_frames, size_t frame_count)
{
  auto* inst = static_cast<KPEmulatorCoreInstance*>(ctx);
  if (!inst || !inst->params.on_audio_samples || inst->paused.load() || !inst->started.load())
    return frame_count;
  return inst->params.on_audio_samples(inst->params.callback_context, stereo_frames, frame_count);
}

int32_t dolphin_attach_metal_layer(KPEmulatorCoreHandle handle, void* metal_layer)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst)
    return -1;
  inst->params.metal_layer = metal_layer;
  if (inst->started.load() && g_presenter && metal_layer != nullptr)
  {
    void (^resize_block)(void) = ^{
      if (g_presenter)
      {
        g_presenter->ChangeSurface(metal_layer);
        g_presenter->ResizeSurface();
      }
    };
    if (Core::IsHostThread())
      resize_block();
    else
      DOLHostQueueRunAsync(resize_block);
  }
  return 0;
}

int32_t dolphin_start(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst)
    return -1;

  std::lock_guard<std::mutex> lock(inst->lifecycle_mutex);
  if (inst->started.load())
    return 0;

  if (!inst->params.metal_layer)
  {
    std::fprintf(stderr, "[KernelCoreDolphin] CAMetalLayer not attached prior to start()\n");
    return -2;
  }

  // Determine Sys/ and User/ directories before UICommon::Init().
  std::string sys_dir = first_existing_dir({
      inst->system_dir + "/dolphin-emu/Sys",
      inst->fallback_system_dir + "/dolphin-emu/Sys",
      inst->fallback_system_dir + "/Sys",
  });
  if (sys_dir.empty())
  {
    NSString* fw_sys = [[[NSBundle mainBundle] privateFrameworksURL]
        URLByAppendingPathComponent:@"KernelCoreDolphin.framework/dolphin-emu/Sys"].path;
    if (fw_sys && [[NSFileManager defaultManager] fileExistsAtPath:fw_sys])
      sys_dir = [fw_sys UTF8String];
  }
  if (!sys_dir.empty())
  {
    if (sys_dir.back() != '/')
      sys_dir.push_back('/');
    File::SetSysDirectory(sys_dir);
  }

  std::error_code ec;
  const std::string user_dir = inst->saves_dir + "/DolphinUser";
  std::filesystem::create_directories(user_dir, ec);

  kp_dolphin_set_active_stream(&inst->params.rom_stream);
  kp_dolphin_set_audio_push(&bridge_audio_push, inst);

  inst->is_wii = (inst->rom_format == "wbfs" || inst->rom_format == "wad" ||
                  inst->game_id.rfind("wii-", 0) == 0);

  __block bool boot_ok = false;
  __block float display_scale = 2.0f;
  dispatch_sync(dispatch_get_main_queue(), ^{
    display_scale = static_cast<float>(UIScreen.mainScreen.scale);
  });

  DOLHostQueueRunSync(^{
    Common::RegisterMsgAlertHandler(&dolphin_host_msg_alert);

    UICommon::SetUserDirectory(user_dir);
    UICommon::CreateDirectories();
    UICommon::Init();

    Config::SetBase(Config::MAIN_USE_GAME_COVERS, false);
    Config::SetBase(Config::MAIN_FASTMEM, false);
    Config::SetBase(Config::MAIN_FASTMEM_ARENA, false);

    Config::SetBase(Config::MAIN_GFX_BACKEND, std::string("Vulkan"));
    const int scale = std::clamp(static_cast<int>(std::lround(inst->params.resolution_scale)), 1, 3);
    Config::SetBase(Config::GFX_EFB_SCALE, scale);
    Config::SetBase(Config::GFX_BACKEND_MULTITHREADING, true);
    Config::SetBase(Config::GFX_SHADER_COMPILATION_MODE,
                    ShaderCompilationMode::AsynchronousSkipRendering);
    Config::SetBase(Config::GFX_WAIT_FOR_SHADERS_BEFORE_STARTING, false);

    const bool has_jit = probe_jit_active();
    if (has_jit)
    {
      if (@available(iOS 26, *))
      {
        Common::SetJitType(probe_device_uses_txm() ? Common::JitType::LuckTXM
                                                   : Common::JitType::LuckNoTXM);
      }
      else
      {
        Common::SetJitType(Common::JitType::Legacy);
      }
      Common::AllocateExecutableMemoryRegion();
      Config::SetBase(Config::MAIN_CPU_CORE, PowerPC::CPUCore::JITARM64);
      Config::SetBase(Config::GFX_VERTEX_LOADER_TYPE, VertexLoaderType::Native);
      Config::SetBase(Config::MAIN_DSP_JIT, true);
    }
    else
    {
      Config::SetBase(Config::MAIN_CPU_CORE, PowerPC::CPUCore::CachedInterpreter);
      Config::SetBase(Config::GFX_VERTEX_LOADER_TYPE, VertexLoaderType::Software);
      Config::SetBase(Config::MAIN_DSP_JIT, false);
    }

    Config::SetBase(Config::MAIN_DSP_HLE, true);
    Config::SetBase(Config::MAIN_AUDIO_BACKEND, AudioCommon::GetDefaultSoundBackend());
    Config::SetBase(Config::MAIN_AUDIO_VOLUME, 100);
    Config::SetBase(Config::MAIN_AUDIO_MUTED, false);

    WindowSystemInfo wsi;
    wsi.type = WindowSystemType::iOS;
    wsi.render_surface = inst->params.metal_layer;
    wsi.render_surface_scale = display_scale;

    VideoBackendBase::ActivateBackend(Config::Get(Config::MAIN_GFX_BACKEND));
    UICommon::InitControllers(wsi);

    import_touchscreen_profile(Pad::GetConfig());
    import_touchscreen_profile(Wiimote::GetConfig());

    Config::SetBase(Config::GetInfoForSIDevice(0), SerialInterface::SIDEVICE_GC_CONTROLLER);
    if (inst->is_wii)
    {
      Config::SetBase(Config::GetInfoForWiimoteSource(0), WiimoteSource::Emulated);
      set_wiimote_extension(WiimoteEmu::ExtensionNumber::NUNCHUK);
      inst->layout.store(ActiveDolphinLayout::WiimoteNunchuk);
    }
    else
    {
      Config::SetBase(Config::GetInfoForWiimoteSource(0), WiimoteSource::None);
      inst->layout.store(ActiveDolphinLayout::GameCube);
    }

    DolphinAnalytics::Instance().ReportDolphinStart("ios");

    auto& system = Core::System::GetInstance();
    std::unique_ptr<BootParameters> boot =
        BootParameters::GenerateFromFile(inst->virtual_path, BootSessionData());
    if (!boot)
    {
      std::fprintf(stderr, "[KernelCoreDolphin] BootParameters::GenerateFromFile failed for %s\n",
                   inst->virtual_path.c_str());
      return;
    }

    boot_ok = BootManager::BootCore(system, std::move(boot), wsi);
    if (!boot_ok)
    {
      std::fprintf(stderr, "[KernelCoreDolphin] BootManager::BootCore failed\n");
      return;
    }
  });

  if (!boot_ok)
  {
    DOLHostQueueRunSync(^{
      UICommon::ShutdownControllers();
      UICommon::Shutdown();
    });
    kp_dolphin_set_audio_push(nullptr, nullptr);
    kp_dolphin_clear_active_stream();
    return -3;
  }

  auto& system = Core::System::GetInstance();
  for (int i = 0; i < 200 && Core::GetState(system) == Core::State::Starting; ++i)
    std::this_thread::sleep_for(std::chrono::milliseconds(15));

  if (inst->params.on_av_info)
  {
    inst->params.on_av_info(inst->params.callback_context, 60.0, 48000.0, 640, 480, 4.0 / 3.0);
  }

  inst->paused.store(false);
  inst->stop_requested.store(false);
  inst->started.store(true);
  inst->input_thread = std::thread(&input_thread_main, inst);
  return 0;
}

void dolphin_pause(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load())
    return;
  inst->paused.store(true);
  DOLHostQueueRunSync(^{
    auto& system = Core::System::GetInstance();
    if (Core::IsRunning(system))
      Core::SetState(system, Core::State::Paused);
  });
}

void dolphin_resume(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load())
    return;
  DOLHostQueueRunSync(^{
    auto& system = Core::System::GetInstance();
    if (Core::IsRunning(system))
      Core::SetState(system, Core::State::Running);
  });
  inst->paused.store(false);
}

void dolphin_stop(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst)
    return;

  std::lock_guard<std::mutex> lock(inst->lifecycle_mutex);
  inst->stop_requested.store(true);
  if (inst->input_thread.joinable())
    inst->input_thread.join();

  if (inst->started.exchange(false))
  {
    clear_touchscreen_states();
    DOLHostQueueRunSync(^{
      auto& system = Core::System::GetInstance();
      if (Core::IsRunningOrStarting(system))
      {
        Core::Stop(system);
        for (int i = 0; i < 400 && Core::GetState(system) != Core::State::Uninitialized; ++i)
          std::this_thread::sleep_for(std::chrono::milliseconds(10));
      }
      Config::Save();
      Core::Shutdown(system);
      UICommon::ShutdownControllers();
      UICommon::Shutdown();
    });
  }

  kp_dolphin_set_audio_push(nullptr, nullptr);
  kp_dolphin_clear_active_stream();
}

void dolphin_destroy(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst)
    return;
  dolphin_stop(handle);
  delete inst;
}

int32_t dolphin_save_state(KPEmulatorCoreHandle handle, const char* file_path)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load() || !file_path || file_path[0] == '\0')
    return -1;

  std::string path(file_path);
  DOLHostQueueRunSync(^{
    auto& system = Core::System::GetInstance();
    if (Core::IsRunning(system))
      State::SaveAs(system, path, true);
  });
  return 0;
}

int32_t dolphin_load_state(KPEmulatorCoreHandle handle, const char* file_path)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load() || !file_path || file_path[0] == '\0')
    return -1;

  std::string path(file_path);
  std::error_code ec;
  if (!std::filesystem::exists(path, ec))
    return -2;

  DOLHostQueueRunSync(^{
    auto& system = Core::System::GetInstance();
    if (Core::IsRunning(system))
      State::LoadAs(system, path);
  });
  return 0;
}

int32_t dolphin_save_sram(KPEmulatorCoreHandle)
{
  // Dolphin persists Memory Cards and Wii NAND asynchronously into UserDir directly.
  return 0;
}

double dolphin_get_current_fps(KPEmulatorCoreHandle handle)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !inst->started.load())
    return 0.0;
  return g_perf_metrics.GetFPS();
}

void dolphin_set_core_option(KPEmulatorCoreHandle handle, const char* key, const char* value)
{
  auto* inst = reinterpret_cast<KPEmulatorCoreInstance*>(handle);
  if (!inst || !key || !value)
    return;

  if (std::strcmp(key, "dolphin_wiimote_default_device") == 0)
  {
    clear_touchscreen_states();
    std::string val(value);
    void (^apply_ext)(WiimoteEmu::ExtensionNumber) = ^(WiimoteEmu::ExtensionNumber ext) {
      set_wiimote_extension(ext);
    };
    WiimoteEmu::ExtensionNumber ext = WiimoteEmu::ExtensionNumber::NUNCHUK;
    if (val == "gamecube")
    {
      inst->layout.store(ActiveDolphinLayout::GameCube);
      ext = WiimoteEmu::ExtensionNumber::NONE;
    }
    else if (val == "classic")
    {
      inst->layout.store(ActiveDolphinLayout::Classic);
      ext = WiimoteEmu::ExtensionNumber::CLASSIC;
    }
    else
    {
      inst->layout.store(ActiveDolphinLayout::WiimoteNunchuk);
      ext = WiimoteEmu::ExtensionNumber::NUNCHUK;
    }
    if (Core::IsHostThread())
      apply_ext(ext);
    else
      DOLHostQueueRunAsync(^{ apply_ext(ext); });
  }
}

}  // namespace

// MARK: - RetroAchievements memory hooks

namespace
{
constexpr uint32_t kRetroMemorySystemRAM = 2;  // RETRO_MEMORY_SYSTEM_RAM

retro_memory_descriptor g_ach_descriptors[2];
retro_memory_map g_ach_memory_map{};

/// GameCube MEM1 (24 MB at 0x80000000) and, on Wii, MEM2 (64 MB at 0x90000000), laid out the
/// way rcheevos maps console addresses (`rc_consoles` GameCube/Wii regions). Dolphin keeps
/// emulated RAM in guest (big-endian) byte order, which is what RetroAchievements sets expect.
const void* dolphin_ach_get_memory_map(KPEmulatorCoreHandle)
{
  auto& system = Core::System::GetInstance();
  if (!Core::IsRunning(system))
    return nullptr;
  auto& memory = system.GetMemory();
  u8* ram = memory.GetRAM();
  if (!ram || memory.GetRamSizeReal() == 0)
    return nullptr;

  std::memset(g_ach_descriptors, 0, sizeof(g_ach_descriptors));
  unsigned count = 0;
  g_ach_descriptors[count].ptr = ram;
  g_ach_descriptors[count].start = 0x80000000;
  g_ach_descriptors[count].len = memory.GetRamSizeReal();
  ++count;

  u8* exram = memory.GetEXRAM();
  if (system.IsWii() && exram && memory.GetExRamSizeReal() > 0)
  {
    g_ach_descriptors[count].ptr = exram;
    g_ach_descriptors[count].start = 0x90000000;
    g_ach_descriptors[count].len = memory.GetExRamSizeReal();
    ++count;
  }

  g_ach_memory_map.descriptors = g_ach_descriptors;
  g_ach_memory_map.num_descriptors = count;
  return &g_ach_memory_map;
}

int32_t dolphin_ach_get_memory_region(KPEmulatorCoreHandle, uint32_t retro_memory_id, uint8_t** out_data,
                                      size_t* out_size)
{
  if (!out_data || !out_size || retro_memory_id != kRetroMemorySystemRAM)
    return -1;
  auto& system = Core::System::GetInstance();
  if (!Core::IsRunning(system))
    return -1;
  auto& memory = system.GetMemory();
  if (!memory.GetRAM() || memory.GetRamSizeReal() == 0)
    return -1;
  *out_data = memory.GetRAM();
  *out_size = memory.GetRamSizeReal();
  return 0;
}

void dolphin_ach_set_frame_callback(KPEmulatorCoreHandle, void (*on_frame)(void* context), void* context)
{
  kp_dolphin_set_frame_callback(on_frame, context);
}
}  // namespace

extern "C" __attribute__((visibility("default"))) int32_t kp_core_achievement_hooks(KPCoreAchievementHooks* out_hooks)
{
  if (!out_hooks)
    return -1;
  out_hooks->get_memory_map = &dolphin_ach_get_memory_map;
  out_hooks->get_memory_region = &dolphin_ach_get_memory_region;
  out_hooks->set_frame_callback = &dolphin_ach_set_frame_callback;
  return 0;
}

extern "C" int32_t kp_create_emulator_core(const KPCoreInitParams* params, KPEmulatorCoreVTable* out_vtable)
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
  inst->rom_format = params->rom_format ? params->rom_format : "iso";
  for (char& c : inst->rom_format)
    c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));

  inst->saves_dir = params->saves_dir ? params->saves_dir : "";
  inst->system_dir = params->system_files_dir ? params->system_files_dir : "";
  inst->fallback_system_dir = params->fallback_system_dir ? params->fallback_system_dir : "";
  inst->shader_dir = params->shader_cache_dir ? params->shader_cache_dir : "";

  std::string safe_id;
  for (unsigned char ch : inst->game_id)
    safe_id.push_back((std::isalnum(ch) || ch == '-' || ch == '_') ? static_cast<char>(ch) : '_');
  if (safe_id.empty())
    safe_id = "disc";
  inst->virtual_path = "csvfs://" + safe_id + (inst->rom_format.empty() ? "" : "." + inst->rom_format);

  std::memset(out_vtable, 0, sizeof(*out_vtable));
  out_vtable->instance = reinterpret_cast<KPEmulatorCoreHandle>(inst);
  out_vtable->attach_metal_layer = &dolphin_attach_metal_layer;
  out_vtable->start = &dolphin_start;
  out_vtable->pause = &dolphin_pause;
  out_vtable->resume = &dolphin_resume;
  out_vtable->stop = &dolphin_stop;
  out_vtable->destroy = &dolphin_destroy;
  out_vtable->save_state = &dolphin_save_state;
  out_vtable->load_state = &dolphin_load_state;
  out_vtable->save_sram = &dolphin_save_sram;
  out_vtable->get_current_fps = &dolphin_get_current_fps;
  out_vtable->set_core_option = &dolphin_set_core_option;
  return 0;
}
