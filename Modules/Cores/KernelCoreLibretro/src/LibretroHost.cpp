#include "LibretroVfsBridge.hpp"
#include "LibretroVulkanFrontend.hpp"
#include "kernel_core_abi.h"
#include "kernel_core_achievements.h"
#include "kernel_core_extras.h"
#include "libretro.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cctype>
#include <cstdarg>
#include <deque>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <unistd.h>
#include <filesystem>
#include <fstream>
#include <memory>
#include <cmath>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#if defined(__APPLE__)
#include <pthread/qos.h>
extern "C" int csops(pid_t pid, unsigned int ops, void* useraddr, size_t usersize);
#endif

namespace fs = std::filesystem;

namespace {

using fn_retro_api_version_t = unsigned (RETRO_CALLCONV *)(void);
using fn_retro_get_system_info_t = void (RETRO_CALLCONV *)(struct retro_system_info*);
using fn_retro_get_system_av_info_t = void (RETRO_CALLCONV *)(struct retro_system_av_info*);
using fn_retro_set_environment_t = void (RETRO_CALLCONV *)(retro_environment_t);
using fn_retro_set_video_refresh_t = void (RETRO_CALLCONV *)(retro_video_refresh_t);
using fn_retro_set_audio_sample_t = void (RETRO_CALLCONV *)(retro_audio_sample_t);
using fn_retro_set_audio_sample_batch_t = void (RETRO_CALLCONV *)(retro_audio_sample_batch_t);
using fn_retro_set_input_poll_t = void (RETRO_CALLCONV *)(retro_input_poll_t);
using fn_retro_set_input_state_t = void (RETRO_CALLCONV *)(retro_input_state_t);
using fn_retro_set_controller_port_device_t = void (RETRO_CALLCONV *)(unsigned, unsigned);
using fn_retro_init_t = void (RETRO_CALLCONV *)(void);
using fn_retro_deinit_t = void (RETRO_CALLCONV *)(void);
using fn_retro_load_game_t = bool (RETRO_CALLCONV *)(const struct retro_game_info*);
using fn_retro_unload_game_t = void (RETRO_CALLCONV *)(void);
using fn_retro_run_t = void (RETRO_CALLCONV *)(void);
using fn_retro_serialize_size_t = size_t (RETRO_CALLCONV *)(void);
using fn_retro_serialize_t = bool (RETRO_CALLCONV *)(void*, size_t);
using fn_retro_unserialize_t = bool (RETRO_CALLCONV *)(const void*, size_t);
using fn_retro_get_memory_data_t = void* (RETRO_CALLCONV *)(unsigned);
using fn_retro_get_memory_size_t = size_t (RETRO_CALLCONV *)(unsigned);
using fn_retro_cheat_reset_t = void (RETRO_CALLCONV *)(void);
using fn_retro_cheat_set_t = void (RETRO_CALLCONV *)(unsigned, bool, const char*);

struct LibretroSymbols {
    fn_retro_api_version_t api_version = nullptr;
    fn_retro_get_system_info_t get_system_info = nullptr;
    fn_retro_get_system_av_info_t get_system_av_info = nullptr;
    fn_retro_set_environment_t set_environment = nullptr;
    fn_retro_set_video_refresh_t set_video_refresh = nullptr;
    fn_retro_set_audio_sample_t set_audio_sample = nullptr;
    fn_retro_set_audio_sample_batch_t set_audio_sample_batch = nullptr;
    fn_retro_set_input_poll_t set_input_poll = nullptr;
    fn_retro_set_input_state_t set_input_state = nullptr;
    fn_retro_set_controller_port_device_t set_controller_port_device = nullptr;
    fn_retro_init_t init = nullptr;
    fn_retro_deinit_t deinit = nullptr;
    fn_retro_load_game_t load_game = nullptr;
    fn_retro_unload_game_t unload_game = nullptr;
    fn_retro_run_t run = nullptr;
    fn_retro_serialize_size_t serialize_size = nullptr;
    fn_retro_serialize_t serialize = nullptr;
    fn_retro_unserialize_t unserialize = nullptr;
    fn_retro_get_memory_data_t get_memory_data = nullptr;
    fn_retro_get_memory_size_t get_memory_size = nullptr;
    fn_retro_cheat_reset_t cheat_reset = nullptr;
    fn_retro_cheat_set_t cheat_set = nullptr;

    template <typename T>
    bool resolve(void* handle, const char* name, T& out_fn, bool required = true) {
        out_fn = reinterpret_cast<T>(dlsym(handle, name));
        return !required || out_fn != nullptr;
    }

    bool load_from(void* handle) {
        return resolve(handle, "retro_api_version", api_version)
            && resolve(handle, "retro_get_system_info", get_system_info)
            && resolve(handle, "retro_get_system_av_info", get_system_av_info)
            && resolve(handle, "retro_set_environment", set_environment)
            && resolve(handle, "retro_set_video_refresh", set_video_refresh)
            && resolve(handle, "retro_set_audio_sample", set_audio_sample)
            && resolve(handle, "retro_set_audio_sample_batch", set_audio_sample_batch)
            && resolve(handle, "retro_set_input_poll", set_input_poll)
            && resolve(handle, "retro_set_input_state", set_input_state)
            && resolve(handle, "retro_set_controller_port_device", set_controller_port_device, false)
            && resolve(handle, "retro_init", init)
            && resolve(handle, "retro_deinit", deinit)
            && resolve(handle, "retro_load_game", load_game)
            && resolve(handle, "retro_unload_game", unload_game)
            && resolve(handle, "retro_run", run)
            && resolve(handle, "retro_serialize_size", serialize_size)
            && resolve(handle, "retro_serialize", serialize)
            && resolve(handle, "retro_unserialize", unserialize)
            && resolve(handle, "retro_get_memory_data", get_memory_data)
            && resolve(handle, "retro_get_memory_size", get_memory_size)
            && resolve(handle, "retro_cheat_reset", cheat_reset, false)
            && resolve(handle, "retro_cheat_set", cheat_set, false);
    }
};

struct ContentOverrideEntry {
    std::string extensions;
    bool need_fullpath = false;
};

struct LibretroHostInstance {
    KPCoreInitParams params{};
    std::string core_library_path;
    std::string game_id;
    std::string rom_format;
    std::string saves_dir;
    std::string system_dir;
    std::string fallback_system_dir;
    std::string shader_cache_dir;
    std::string resolved_system_dir;
    std::string virtual_content_path;
    std::string stream_alias_path;

    void* subcore_handle = nullptr;
    LibretroSymbols syms{};
    struct retro_system_info sys_info{};
    struct retro_system_av_info av_info{};
    std::vector<ContentOverrideEntry> content_overrides;
    std::vector<uint8_t> rom_buffer;

    uint32_t pixel_format = KP_PIXEL_FORMAT_0RGB1555;
    std::mutex options_mutex;
    std::unordered_map<std::string, std::string> core_options;
    std::string last_queried_option_value;
    std::atomic<bool> options_dirty{false};
    bool core_initialized = false;
    bool game_loaded = false;
    uint64_t last_sram_hash = 0;

    std::mutex core_mutex;
    std::mutex state_mutex;
    std::condition_variable state_cv;
    std::thread run_thread;
    std::atomic<bool> running{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> stop_requested{false};
    std::atomic<double> current_fps{0.0};

    // Phase 4A: libretro HW render (Vulkan via shared MoltenVK.framework).
    bool hw_render_requested = false;
    bool hw_context_live = false;
    struct retro_hw_render_callback hw_render{};
    std::unique_ptr<kernelplay::LibretroVulkanFrontend> vulkan;
    using fn_set_stream_vtable_t = void (*)(const CSStreamVTable*);
    fn_set_stream_vtable_t set_stream_vtable = nullptr;

    // Achievements (rcheevos in the host app): copy of the core's memory map + per-frame hook.
    std::vector<struct retro_memory_descriptor> memory_descriptors;
    struct retro_memory_map memory_map{};
    std::mutex frame_cb_mutex;
    void (*frame_cb)(void*) = nullptr;
    void* frame_cb_context = nullptr;

    // Extras (kernel_core_extras.h): speed, rewind, run-ahead, rumble, pre-frame hook.
    std::atomic<double> speed{1.0};
    std::atomic<bool> rewind_enabled{false};
    std::atomic<bool> rewinding{false};
    std::atomic<uint32_t> run_ahead_frames{0};
    size_t rewind_capacity_bytes = 0;            // core_mutex
    size_t rewind_used_bytes = 0;                // core_mutex
    uint32_t rewind_interval = 2;                // core_mutex
    uint32_t rewind_frame_counter = 0;           // core_mutex
    std::vector<uint8_t> rewind_current;         // core_mutex: newest captured state
    std::vector<uint8_t> rewind_scratch;         // core_mutex
    std::deque<std::vector<uint8_t>> rewind_deltas; // core_mutex: XOR deltas, oldest first
    std::vector<uint8_t> run_ahead_state;        // core_mutex
    bool run_ahead_broken = false;               // core_mutex
    std::atomic<bool> video_enabled{true};
    std::atomic<bool> audio_enabled{true};
    uint64_t frame_index = 0;                    // emulation thread
    std::mutex extras_cb_mutex;
    void (*rumble_cb)(void*, uint32_t, uint32_t, uint16_t) = nullptr;
    void* rumble_cb_context = nullptr;
    void (*pre_frame_cb)(void*) = nullptr;
    void* pre_frame_cb_context = nullptr;
};

std::mutex g_active_host_mutex;
LibretroHostInstance* g_active_host = nullptr;

std::string sanitize_id(const std::string& raw) {
    std::string out;
    out.reserve(raw.size());
    for (unsigned char c : raw) {
        if (std::isalnum(c) || c == '-' || c == '_') {
            out.push_back(static_cast<char>(c));
        } else {
            out.push_back('_');
        }
    }
    if (out.empty()) out = "rom";
    return out;
}

std::string lowercase_ascii(const std::string& raw) {
    std::string out = raw;
    for (char& c : out) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return out;
}

bool extension_matches_pipe_list(const std::string& ext_lower, const std::string& pipe_list) {
    if (ext_lower.empty() || pipe_list.empty()) return false;
    size_t start = 0;
    while (start < pipe_list.size()) {
        size_t bar = pipe_list.find('|', start);
        if (bar == std::string::npos) bar = pipe_list.size();
        std::string token = lowercase_ascii(pipe_list.substr(start, bar - start));
        if (token == ext_lower) {
            return true;
        }
        start = bar + 1;
    }
    return false;
}

bool dir_has_regular_files(const std::string& dir_path) {
    if (dir_path.empty()) return false;
    std::error_code ec;
    const fs::path p(dir_path);
    if (!fs::exists(p, ec) || !fs::is_directory(p, ec)) return false;
    for (const auto& entry : fs::directory_iterator(p, ec)) {
        std::error_code file_ec;
        if (!entry.is_regular_file(file_ec)) continue;
        const std::string name = entry.path().filename().string();
        if (!name.empty() && name[0] != '.') {
            return true;
        }
    }
    return false;
}

uint64_t fnv1a_hash(const uint8_t* data, size_t size) {
    uint64_t hash = 14695981039346656037ULL;
    for (size_t i = 0; i < size; ++i) {
        hash ^= data[i];
        hash *= 1099511628211ULL;
    }
    return hash;
}

// CS_DEBUGGED (0x10000000) is set once a debugger / JIT enabler (StikDebug, SideJITServer,
// AltJIT) attached to the process, which is the only state where iOS allows RWX pages.
bool host_jit_available() {
#if defined(__APPLE__)
    uint32_t flags = 0;
    if (csops(getpid(), 0, &flags, sizeof(flags)) != 0) {
        return false;
    }
    return (flags & 0x10000000u) != 0;
#else
    return false;
#endif
}

uint32_t map_retro_pixel_format(enum retro_pixel_format fmt) {
    switch (fmt) {
        case RETRO_PIXEL_FORMAT_XRGB8888:
            return KP_PIXEL_FORMAT_XRGB8888;
        case RETRO_PIXEL_FORMAT_RGB565:
            return KP_PIXEL_FORMAT_RGB565;
        case RETRO_PIXEL_FORMAT_0RGB1555:
        default:
            return KP_PIXEL_FORMAT_0RGB1555;
    }
}

void seed_curated_core_options(LibretroHostInstance* host) {
    std::lock_guard<std::mutex> opt_lock(host->options_mutex);
    // PCSX-ReARMed options: force interpreter (No JIT) + auto HLE/real BIOS fallback.
    host->core_options["pcsx_rearmed_bios"] = "auto";
    host->core_options["pcsx_rearmed_drc"] = "disabled";
    host->core_options["pcsx_rearmed_frameskip"] = "0";
    host->core_options["pcsx_rearmed_region"] = "auto";
    host->core_options["pcsx_rearmed_pad1type"] = "standard";
    host->core_options["pcsx_rearmed_neon_interlace_enable"] = "disabled";
    host->core_options["pcsx_rearmed_neon_enhancement_enable"] = "disabled";
    host->core_options["pcsx_rearmed_show_bios_bootlogo"] = "disabled";

    // mGBA options: clean HLE BIOS boot & optimal idle removal for A16 battery/efficiency.
    host->core_options["mgba_skip_bios"] = "ON";
    host->core_options["mgba_use_bios"] = "ON";
    host->core_options["mgba_idle_optimization"] = "Remove Known";
    host->core_options["mgba_frameskip"] = "0";

    // Snes9x options
    host->core_options["snes9x_reduce_sprite_flicker"] = "disabled";
    host->core_options["snes9x_overclock_superfx"] = "100%";

    // melonDS DS: touch via RETRO_DEVICE_POINTER, direct boot with the user's BIOS/firmware when
    // present (falls back to the built-in FreeBIOS), interpreter (no JIT), software renderer
    // (the host only offers Vulkan HW render). Layout switched live from the session toolbar.
    host->core_options["melonds_console_mode"] = "ds";
    host->core_options["melonds_sysfile_mode"] = "native";
    host->core_options["melonds_boot_mode"] = "direct";
    host->core_options["melonds_touch_mode"] = "touch";
    host->core_options["melonds_number_of_screen_layouts"] = "1";
    host->core_options["melonds_screen_layout1"] = "top-bottom";
    host->core_options["melonds_screen_gap"] = "0";
    host->core_options["melonds_jit_enable"] = "disabled";
    host->core_options["melonds_render_mode"] = "software";

    // PPSSPP (Phase 4A): IR interpreter unless a JIT enabler attached (CS_DEBUGGED), Vulkan via
    // MoltenVK, internal resolution from the session's resolution scale (1x/2x/3x).
    const bool jit = host_jit_available();
    host->core_options["ppsspp_cpu_core"] = jit ? "JIT" : "IR JIT";
    host->core_options["ppsspp_backend"] = "auto";
    const int scale = std::clamp(static_cast<int>(std::lround(host->params.resolution_scale)), 1, 3);
    host->core_options["ppsspp_internal_resolution"] =
        scale == 3 ? "1440x816" : (scale == 2 ? "960x544" : "480x272");
    host->core_options["ppsspp_frameskip"] = "disabled";
    host->core_options["ppsspp_fast_memory"] = "enabled";
    host->core_options["ppsspp_language"] = "Automatic";

    // Azahar (Phase 4B): Vulkan via MoltenVK (auto = frontend preferred HW render), Dynarmic
    // only with a JIT enabler (the KernelPlay build honours GET_JIT_CAPABLE on iOS), touch via
    // RETRO_DEVICE_POINTER (whole-frame coords, clamped by the core to the bottom screen),
    // user dir = <saves>/Azahar (sysdata synced from Documents/System*/3ds by the app).
    host->core_options["citra_graphics_api"] = "Vulkan"; // explicit: shared MoltenVK via frontend negotiation
    host->core_options["citra_use_cpu_jit"] = jit ? "enabled" : "disabled";
    host->core_options["citra_use_hw_shader"] = "enabled";
    host->core_options["citra_use_disk_shader_cache"] = "enabled";
    host->core_options["citra_resolution_factor"] = std::to_string(scale);
    host->core_options["citra_layout_option"] = "default";
    host->core_options["citra_swap_screen"] = "Top";
    host->core_options["citra_use_libretro_save_path"] = "LibRetro Default";
    host->core_options["citra_enable_touch_touchscreen"] = "enabled";
    host->core_options["citra_enable_mouse_touchscreen"] = "disabled";

    // Dolphin (Phase 4C): JITARM64 only with a JIT enabler (the core also probes
    // GET_JIT_CAPABLE and falls back by itself), CachedInterpreter otherwise. Fastmem needs
    // a huge reserved mapping that iOS refuses without the extended-VA entitlement, so it
    // stays off. Vulkan via MoltenVK, async shader compilation (skip drawing) to avoid
    // stutter, EFB scale from the session's resolution scale. Wii port device comes from the
    // touch layout (GC / Wiimote+Nunchuk / Classic), updated live via core_set_core_option.
    host->core_options["dolphin_cpu_core"] = jit ? "4" : "5";
    host->core_options["dolphin_fastmem"] = "disabled";
    host->core_options["dolphin_fastmem_arena"] = "disabled";
    host->core_options["dolphin_renderer"] = "Hardware";
    host->core_options["dolphin_efb_scale"] = std::to_string(scale);
    host->core_options["dolphin_shader_compilation_mode"] = "3";
    host->core_options["dolphin_wait_for_shaders"] = "disabled";
    host->core_options["dolphin_dsp_hle"] = "enabled";
    host->core_options["dolphin_dsp_jit"] = jit ? "enabled" : "disabled";
    host->core_options["dolphin_wiimote_default_device"] = "nunchuk";
    host->core_options["dolphin_ir_mode"] = "2"; // Wiimote pointer follows RETRO_DEVICE_POINTER (touch)
    host->core_options["dolphin_widescreen_hack"] = "disabled";

    // SwanStation (PS1 quality engine): Vulkan HW renderer via MoltenVK, internal resolution from
    // the session scale, PGXP geometry correction. The recompiler needs JIT; without it the
    // cached interpreter is used (the recompiler would fault on W^X pages).
    host->core_options["swanstation_GPU_Renderer"] = "Vulkan";
    host->core_options["swanstation_GPU_ResolutionScale"] = std::to_string(scale);
    host->core_options["swanstation_GPU_PGXPEnable"] = "true";
    host->core_options["swanstation_GPU_PGXPCulling"] = "true";
    host->core_options["swanstation_GPU_TrueColor"] = "true";
    host->core_options["swanstation_CPU_ExecutionMode"] = jit ? "Recompiler" : "CachedInterpreter";
    host->core_options["swanstation_CPU_FastmemMode"] = "LUT";
    host->core_options["swanstation_CDROM_LoadImageToRAM"] = "false";
    host->core_options["swanstation_CDROM_PreCacheCHD"] = "false";
    host->core_options["swanstation_Console_Region"] = "Auto";

    // Mupen64Plus-Next: GLideN64 needs GL (not offered), so ParaLLEl-RDP over Vulkan, which
    // requires an LLE RSP: ParaLLEl-RSP (Lightning JIT) only with a JIT enabler, CXD4 otherwise.
    // The iOS build has no CPU dynarec, so the cached interpreter is the fastest R4300 backend.
    host->core_options["mupen64plus-rdp-plugin"] = "parallel";
    host->core_options["mupen64plus-rsp-plugin"] = jit ? "parallel" : "cxd4";
    host->core_options["mupen64plus-cpucore"] = "cached_interpreter";
    host->core_options["mupen64plus-parallel-rdp-upscaling"] = scale >= 2 ? "2x" : "1x";
    host->core_options["mupen64plus-parallel-rdp-synchronous"] = "True";
    host->core_options["mupen64plus-FrameDuping"] = "True";

    // Genesis Plus GX: cheap core, upstream defaults except auto region/hardware detection.
    host->core_options["genesis_plus_gx_system_hw"] = "auto";
    host->core_options["genesis_plus_gx_region_detect"] = "auto";
}

void register_option_if_unset(LibretroHostInstance* host, const char* key, const char* def_val) {
    if (!key || !def_val) return;
    std::lock_guard<std::mutex> opt_lock(host->options_mutex);
    if (host->core_options.find(key) == host->core_options.end()) {
        host->core_options.emplace(key, def_val);
    }
}

void RETRO_CALLCONV host_log_printf(enum retro_log_level level, const char* fmt, ...) {
    if (!fmt) return;
    if (level < RETRO_LOG_WARN) {
        // Keep stdout/stderr clean during normal INFO/DEBUG chatter on iOS.
        return;
    }
    va_list args;
    va_start(args, fmt);
    std::fprintf(stderr, "[KernelLibretro:%d] ", static_cast<int>(level));
    std::vfprintf(stderr, fmt, args);
    va_end(args);
}

void emit_av_info(LibretroHostInstance* host) {
    if (!host || !host->params.on_av_info) return;
    const auto& g = host->av_info.geometry;
    const auto& t = host->av_info.timing;
    const double aspect = g.aspect_ratio > 0.0f
        ? static_cast<double>(g.aspect_ratio)
        : (g.base_height > 0 ? static_cast<double>(g.base_width) / static_cast<double>(g.base_height) : (4.0 / 3.0));
    host->params.on_av_info(
        host->params.callback_context,
        t.fps > 1.0 ? t.fps : 60.0,
        t.sample_rate > 1000.0 ? t.sample_rate : 44100.0,
        g.base_width > 0 ? g.base_width : 240u,
        g.base_height > 0 ? g.base_height : 160u,
        aspect
    );
}

bool RETRO_CALLCONV host_set_rumble_state(unsigned port, enum retro_rumble_effect effect, uint16_t strength) {
    LibretroHostInstance* host = g_active_host;
    if (!host) return false;
    void (*cb)(void*, uint32_t, uint32_t, uint16_t) = nullptr;
    void* ctx = nullptr;
    {
        std::lock_guard<std::mutex> lock(host->extras_cb_mutex);
        cb = host->rumble_cb;
        ctx = host->rumble_cb_context;
    }
    if (!cb) return false;
    cb(ctx, port, static_cast<uint32_t>(effect), strength);
    return true;
}

bool RETRO_CALLCONV host_environment_callback(unsigned cmd, void* data) {
    LibretroHostInstance* host = g_active_host;
    if (!host) return false;

    const unsigned base_cmd = cmd & ~(RETRO_ENVIRONMENT_EXPERIMENTAL | RETRO_ENVIRONMENT_PRIVATE);

    switch (cmd) {
        case RETRO_ENVIRONMENT_SET_ROTATION:
            return true;

        case RETRO_ENVIRONMENT_GET_OVERSCAN:
            if (data) *static_cast<bool*>(data) = false;
            return true;

        case RETRO_ENVIRONMENT_GET_CAN_DUPE:
            if (data) *static_cast<bool*>(data) = true;
            return true;

        case RETRO_ENVIRONMENT_SET_MESSAGE:
            return true;

        case RETRO_ENVIRONMENT_SHUTDOWN:
            host->stop_requested.store(true);
            return true;

        case RETRO_ENVIRONMENT_SET_PERFORMANCE_LEVEL:
            return true;

        case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
            if (!data) return false;
            *static_cast<const char**>(data) = host->resolved_system_dir.c_str();
            return true;

        case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: {
            if (!data) return false;
            const auto fmt = *static_cast<const enum retro_pixel_format*>(data);
            if (fmt != RETRO_PIXEL_FORMAT_0RGB1555
                && fmt != RETRO_PIXEL_FORMAT_XRGB8888
                && fmt != RETRO_PIXEL_FORMAT_RGB565) {
                return false;
            }
            host->pixel_format = map_retro_pixel_format(fmt);
            return true;
        }

        case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
        case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
            return true;

        case RETRO_ENVIRONMENT_GET_VARIABLE: {
            if (!data) return false;
            auto* var = static_cast<struct retro_variable*>(data);
            if (!var->key) {
                var->value = nullptr;
                return false;
            }
            std::lock_guard<std::mutex> opt_lock(host->options_mutex);
            const auto it = host->core_options.find(var->key);
            if (it != host->core_options.end()) {
                host->last_queried_option_value = it->second;
                var->value = host->last_queried_option_value.c_str();
                return true;
            }
            var->value = nullptr;
            return false;
        }

        case RETRO_ENVIRONMENT_SET_VARIABLES: {
            if (!data) return false;
            const auto* vars = static_cast<const struct retro_variable*>(data);
            for (size_t i = 0; vars[i].key != nullptr; ++i) {
                if (!vars[i].value) continue;
                const char* semi = std::strchr(vars[i].value, ';');
                if (!semi) continue;
                const char* vals = semi + 1;
                while (*vals == ' ') ++vals;
                const char* bar = std::strchr(vals, '|');
                std::string def_val = bar ? std::string(vals, static_cast<size_t>(bar - vals)) : std::string(vals);
                register_option_if_unset(host, vars[i].key, def_val.c_str());
            }
            return true;
        }

        case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE:
            if (data) *static_cast<bool*>(data) = host->options_dirty.exchange(false);
            return true;

        case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
            return true;

        case RETRO_ENVIRONMENT_GET_LIBRETRO_PATH:
            if (!data) return false;
            *static_cast<const char**>(data) = host->core_library_path.c_str();
            return true;

        case RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE:
            if (!data) return false;
            static_cast<struct retro_rumble_interface*>(data)->set_rumble_state = &host_set_rumble_state;
            return true;

        case RETRO_ENVIRONMENT_GET_INPUT_DEVICE_CAPABILITIES:
            if (data) {
                *static_cast<uint64_t*>(data) =
                    (1ULL << RETRO_DEVICE_JOYPAD)
                    | (1ULL << RETRO_DEVICE_ANALOG)
                    | (1ULL << RETRO_DEVICE_POINTER);
            }
            return true;

        case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
            if (!data) return false;
            static_cast<struct retro_log_callback*>(data)->log = &host_log_printf;
            return true;

        case RETRO_ENVIRONMENT_GET_CORE_ASSETS_DIRECTORY:
            if (!data) return false;
            *static_cast<const char**>(data) = host->resolved_system_dir.c_str();
            return true;

        case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
            if (!data) return false;
            *static_cast<const char**>(data) = host->saves_dir.c_str();
            return true;

        case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO:
            if (!data) return false;
            host->av_info = *static_cast<const struct retro_system_av_info*>(data);
            emit_av_info(host);
            return true;

        case RETRO_ENVIRONMENT_SET_MEMORY_MAPS: {
            // The core may free its descriptor array after the call, so keep a copy for rcheevos.
            if (!data) return false;
            const auto* map = static_cast<const struct retro_memory_map*>(data);
            host->memory_descriptors.assign(map->descriptors, map->descriptors + map->num_descriptors);
            host->memory_map.descriptors = host->memory_descriptors.data();
            host->memory_map.num_descriptors = static_cast<unsigned>(host->memory_descriptors.size());
            return true;
        }

        case RETRO_ENVIRONMENT_SET_GEOMETRY:
            if (!data) return false;
            host->av_info.geometry = *static_cast<const struct retro_game_geometry*>(data);
            emit_av_info(host);
            return true;

        case RETRO_ENVIRONMENT_GET_USERNAME:
            if (!data) return false;
            *static_cast<const char**>(data) = "KernelPlay";
            return true;

        case RETRO_ENVIRONMENT_GET_LANGUAGE:
            if (!data) return false;
            *static_cast<unsigned*>(data) = RETRO_LANGUAGE_SPANISH;
            return true;

        case RETRO_ENVIRONMENT_SET_SUPPORT_ACHIEVEMENTS:
        case RETRO_ENVIRONMENT_SET_SERIALIZATION_QUIRKS:
            return true;

        case RETRO_ENVIRONMENT_GET_VFS_INTERFACE:
            return kp_vfs_bridge_handle_get_interface(static_cast<struct retro_vfs_interface_info*>(data));

        case RETRO_ENVIRONMENT_GET_AUDIO_VIDEO_ENABLE:
            // Video (1) + Audio (2). Run-ahead and fast-forward turn them off for hidden frames.
            if (data) {
                *static_cast<int*>(data) =
                    (host->video_enabled.load() ? 1 : 0) | (host->audio_enabled.load() ? 2 : 0);
            }
            return true;

        case RETRO_ENVIRONMENT_GET_INPUT_BITMASKS:
            return true;

        case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION:
            if (data) *static_cast<unsigned*>(data) = 2u;
            return true;

        case RETRO_ENVIRONMENT_SET_CORE_OPTIONS: {
            if (!data) return false;
            const auto* defs = static_cast<const struct retro_core_option_definition*>(data);
            for (size_t i = 0; defs[i].key != nullptr; ++i) {
                register_option_if_unset(host, defs[i].key, defs[i].default_value);
            }
            return true;
        }

        case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_INTL: {
            if (!data) return false;
            const auto* intl = static_cast<const struct retro_core_options_intl*>(data);
            const auto* defs = intl->local ? intl->local : intl->us;
            if (!defs) return false;
            for (size_t i = 0; defs[i].key != nullptr; ++i) {
                register_option_if_unset(host, defs[i].key, defs[i].default_value);
            }
            return true;
        }

        case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2: {
            if (!data) return false;
            const auto* v2 = static_cast<const struct retro_core_options_v2*>(data);
            if (!v2->definitions) return false;
            for (size_t i = 0; v2->definitions[i].key != nullptr; ++i) {
                register_option_if_unset(host, v2->definitions[i].key, v2->definitions[i].default_value);
            }
            return true;
        }

        case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2_INTL: {
            if (!data) return false;
            const auto* v2i = static_cast<const struct retro_core_options_v2_intl*>(data);
            const auto* v2 = v2i->local ? v2i->local : v2i->us;
            if (!v2 || !v2->definitions) return false;
            for (size_t i = 0; v2->definitions[i].key != nullptr; ++i) {
                register_option_if_unset(host, v2->definitions[i].key, v2->definitions[i].default_value);
            }
            return true;
        }

        case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_DISPLAY:
        case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_UPDATE_DISPLAY_CALLBACK:
        case RETRO_ENVIRONMENT_GET_MESSAGE_INTERFACE_VERSION:
            if (cmd == RETRO_ENVIRONMENT_GET_MESSAGE_INTERFACE_VERSION && data) {
                *static_cast<unsigned*>(data) = 0u;
            }
            return true;

        case RETRO_ENVIRONMENT_GET_INPUT_MAX_USERS:
            if (data) *static_cast<unsigned*>(data) = 1u;
            return true;

        case RETRO_ENVIRONMENT_SET_CONTENT_INFO_OVERRIDE: {
            if (!data) return false;
            const auto* overrides = static_cast<const struct retro_system_content_info_override*>(data);
            for (size_t i = 0; overrides[i].extensions != nullptr; ++i) {
                host->content_overrides.push_back(ContentOverrideEntry{
                    overrides[i].extensions,
                    overrides[i].need_fullpath
                });
            }
            return true;
        }

        case RETRO_ENVIRONMENT_GET_JIT_CAPABLE:
            if (data) *static_cast<bool*>(data) = host_jit_available();
            return true;

        case RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER:
            if (!data) return false;
            *static_cast<unsigned*>(data) = kernelplay::LibretroVulkanFrontend::is_moltenvk_available()
                ? static_cast<unsigned>(RETRO_HW_CONTEXT_VULKAN)
                : static_cast<unsigned>(RETRO_HW_CONTEXT_NONE);
            return true;

        case RETRO_ENVIRONMENT_SET_HW_RENDER: {
            if (!data) return false;
            auto* cb = static_cast<struct retro_hw_render_callback*>(data);
            // Only Vulkan (MoltenVK) is offered; GL/GLES cores fall back to software rendering.
            if (cb->context_type != RETRO_HW_CONTEXT_VULKAN
                || !kernelplay::LibretroVulkanFrontend::is_moltenvk_available()) {
                return false;
            }
            cb->get_current_framebuffer = nullptr;
            cb->get_proc_address = nullptr;
            host->hw_render = *cb;
            host->hw_render_requested = true;
            if (!host->vulkan) {
                host->vulkan = std::make_unique<kernelplay::LibretroVulkanFrontend>();
            }
            return true;
        }

        case RETRO_ENVIRONMENT_SET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE:
            if (!data || !host->vulkan) return false;
            host->vulkan->set_negotiation_interface(data);
            return true;

        case RETRO_ENVIRONMENT_GET_HW_RENDER_INTERFACE: {
            if (!data || !host->vulkan || !host->vulkan->is_ready()) return false;
            *static_cast<const struct retro_hw_render_interface**>(data) = host->vulkan->hw_render_interface();
            return true;
        }

        case RETRO_ENVIRONMENT_GET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_SUPPORT: {
            if (!data) return false;
            auto* support = static_cast<struct retro_hw_render_context_negotiation_interface*>(data);
            if (support->interface_type == RETRO_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_VULKAN) {
                support->interface_version = 1; // v1 create_device path only
                return true;
            }
            support->interface_version = 0;
            return true;
        }

        case RETRO_ENVIRONMENT_GET_FASTFORWARDING:
            if (data) *static_cast<bool*>(data) = host->speed.load() > 1.01;
            return true;

        default:
            (void)base_cmd;
            return false;
    }
}

void RETRO_CALLCONV host_video_refresh(
    const void* data,
    unsigned width,
    unsigned height,
    size_t pitch
) {
    LibretroHostInstance* host = g_active_host;
    if (!host || !data || width == 0 || height == 0) {
        return; // Null data means duplicate frame; Metal layer keeps prior texture.
    }
    if (!host->video_enabled.load()) {
        return; // Hidden run-ahead / skipped fast-forward frame.
    }
    uint32_t frame_format = host->pixel_format;
    if (data == RETRO_HW_FRAME_BUFFER_VALID) {
        if (!host->vulkan || !host->vulkan->is_ready()) {
            return;
        }
        const void* pixels = nullptr;
        size_t hw_pitch = 0;
        if (!host->vulkan->readback(width, height, &pixels, &hw_pitch)) {
            return;
        }
        data = pixels;
        pitch = hw_pitch;
        frame_format = KP_PIXEL_FORMAT_XRGB8888;
    }
    if (host->params.on_video_frame) {
        const auto& g = host->av_info.geometry;
        const double aspect = g.aspect_ratio > 0.0f
            ? static_cast<double>(g.aspect_ratio)
            : (height > 0 ? static_cast<double>(width) / static_cast<double>(height) : (4.0 / 3.0));
        host->params.on_video_frame(
            host->params.callback_context,
            data,
            width,
            height,
            pitch,
            frame_format,
            aspect
        );
    }
}

void RETRO_CALLCONV host_audio_sample(int16_t left, int16_t right) {
    LibretroHostInstance* host = g_active_host;
    if (!host || !host->params.on_audio_samples || !host->audio_enabled.load()) return;
    const int16_t stereo[2] = { left, right };
    host->params.on_audio_samples(host->params.callback_context, stereo, 1);
}

size_t RETRO_CALLCONV host_audio_sample_batch(const int16_t* data, size_t frames) {
    LibretroHostInstance* host = g_active_host;
    if (!host || !data || frames == 0) return frames;
    if (host->params.on_audio_samples && host->audio_enabled.load()) {
        host->params.on_audio_samples(host->params.callback_context, data, frames);
    }
    return frames;
}

void RETRO_CALLCONV host_input_poll(void) {
    LibretroHostInstance* host = g_active_host;
    if (!host || !host->params.on_input_poll) return;
    host->params.on_input_poll(host->params.callback_context);
}

int16_t RETRO_CALLCONV host_input_state(
    unsigned port,
    unsigned device,
    unsigned index,
    unsigned id
) {
    LibretroHostInstance* host = g_active_host;
    if (!host || !host->params.on_input_state) return 0;

    // Subclassed ids ((n << 8) | base, e.g. Dolphin's Wiimote+Classic) share the base type.
    device &= RETRO_DEVICE_MASK;
    if (device == RETRO_DEVICE_JOYPAD && id == RETRO_DEVICE_ID_JOYPAD_MASK) {
        int16_t mask = 0;
        for (unsigned bit = 0; bit < 16; ++bit) {
            if (host->params.on_input_state(host->params.callback_context, port, device, index, bit) != 0) {
                mask |= static_cast<int16_t>(1 << bit);
            }
        }
        return mask;
    }

    return host->params.on_input_state(host->params.callback_context, port, device, index, id);
}

fs::path sram_file_path(const LibretroHostInstance* host) {
    return fs::path(host->saves_dir) / "save.srm";
}

void load_sram_if_present(LibretroHostInstance* host) {
    if (!host || !host->syms.get_memory_data || !host->syms.get_memory_size) return;
    void* ptr = host->syms.get_memory_data(RETRO_MEMORY_SAVE_RAM);
    const size_t size = host->syms.get_memory_size(RETRO_MEMORY_SAVE_RAM);
    if (!ptr || size == 0) return;

    const fs::path path = sram_file_path(host);
    std::error_code ec;
    if (!fs::exists(path, ec) || !fs::is_regular_file(path, ec)) {
        host->last_sram_hash = fnv1a_hash(static_cast<const uint8_t*>(ptr), size);
        return;
    }

    std::ifstream in(path, std::ios::binary);
    if (!in) return;
    in.read(static_cast<char*>(ptr), static_cast<std::streamsize>(size));
    host->last_sram_hash = fnv1a_hash(static_cast<const uint8_t*>(ptr), size);
}

bool flush_sram_locked(LibretroHostInstance* host) {
    if (!host || !host->game_loaded || !host->syms.get_memory_data || !host->syms.get_memory_size) {
        return true;
    }
    void* ptr = host->syms.get_memory_data(RETRO_MEMORY_SAVE_RAM);
    const size_t size = host->syms.get_memory_size(RETRO_MEMORY_SAVE_RAM);
    if (!ptr || size == 0) return true;

    const auto* bytes = static_cast<const uint8_t*>(ptr);
    const uint64_t hash = fnv1a_hash(bytes, size);
    if (hash == host->last_sram_hash) {
        return true;
    }

    std::error_code ec;
    fs::create_directories(fs::path(host->saves_dir), ec);
    const fs::path dst = sram_file_path(host);
    const fs::path tmp = fs::path(host->saves_dir) / "save.srm.tmp";

    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return false;
    out.write(reinterpret_cast<const char*>(bytes), static_cast<std::streamsize>(size));
    out.flush();
    if (!out) return false;
    out.close();

    fs::rename(tmp, dst, ec);
    if (ec) {
        fs::remove(tmp, ec);
        return false;
    }

    host->last_sram_hash = hash;
    return true;
}

// ---------------------------------------------------------------------------------------------
// Rewind buffer: the newest state is kept whole; older ones are XOR deltas against the next one
// (encoded as [u32 equal-bytes skip][u32 length][length XOR bytes] runs, so unchanged RAM is free).
// ---------------------------------------------------------------------------------------------

constexpr size_t kRewindDeltaOverhead = 64;

void put_u32(std::vector<uint8_t>& out, uint32_t value) {
    uint8_t bytes[4];
    std::memcpy(bytes, &value, 4);
    out.insert(out.end(), bytes, bytes + 4);
}

void xor_delta_encode(const std::vector<uint8_t>& older, const std::vector<uint8_t>& newer, std::vector<uint8_t>& out) {
    out.clear();
    const size_t n = std::min(older.size(), newer.size());
    size_t i = 0;
    while (i < n) {
        const size_t run_start = i;
        while (i < n && older[i] == newer[i]) ++i;
        if (i >= n) break;
        const size_t skip = i - run_start;
        const size_t literal_start = i;
        size_t equal_run = 0;
        size_t j = i;
        while (j < n) {
            if (older[j] == newer[j]) {
                if (++equal_run >= 16) {
                    j -= 15; // literal stops at the first byte of the 16-byte equal run
                    break;
                }
            } else {
                equal_run = 0;
            }
            ++j;
        }
        const size_t length = j - literal_start;
        put_u32(out, static_cast<uint32_t>(skip));
        put_u32(out, static_cast<uint32_t>(length));
        const size_t base = out.size();
        out.resize(base + length);
        for (size_t k = 0; k < length; ++k) {
            out[base + k] = static_cast<uint8_t>(older[literal_start + k] ^ newer[literal_start + k]);
        }
        i = j;
    }
}

void xor_delta_apply(const std::vector<uint8_t>& delta, std::vector<uint8_t>& state) {
    size_t pos = 0;
    size_t i = 0;
    while (i + 8 <= delta.size()) {
        uint32_t skip = 0;
        uint32_t length = 0;
        std::memcpy(&skip, &delta[i], 4);
        std::memcpy(&length, &delta[i + 4], 4);
        i += 8;
        pos += skip;
        if (pos + length > state.size() || i + length > delta.size()) return;
        for (size_t k = 0; k < length; ++k) {
            state[pos + k] ^= delta[i + k];
        }
        pos += length;
        i += length;
    }
}

void rewind_reset_locked(LibretroHostInstance* host) {
    host->rewind_deltas.clear();
    host->rewind_used_bytes = 0;
    host->rewind_frame_counter = 0;
    host->rewind_current.clear();
    host->rewind_current.shrink_to_fit();
    host->rewind_scratch.clear();
    host->rewind_scratch.shrink_to_fit();
}

void rewind_capture_locked(LibretroHostInstance* host) {
    if (++host->rewind_frame_counter < host->rewind_interval) return;
    host->rewind_frame_counter = 0;

    const size_t size = host->syms.serialize_size();
    if (size == 0) return;
    host->rewind_scratch.resize(size);
    if (!host->syms.serialize(host->rewind_scratch.data(), size)) return;

    if (host->rewind_current.size() != size) {
        // First capture (or the state size changed): start a new chain.
        host->rewind_deltas.clear();
        host->rewind_used_bytes = size;
        host->rewind_current.swap(host->rewind_scratch);
        return;
    }

    std::vector<uint8_t> delta;
    xor_delta_encode(host->rewind_current, host->rewind_scratch, delta);
    host->rewind_used_bytes += delta.size() + kRewindDeltaOverhead;
    host->rewind_deltas.push_back(std::move(delta));
    host->rewind_current.swap(host->rewind_scratch);

    while (host->rewind_used_bytes > host->rewind_capacity_bytes && !host->rewind_deltas.empty()) {
        host->rewind_used_bytes -= host->rewind_deltas.front().size() + kRewindDeltaOverhead;
        host->rewind_deltas.pop_front();
    }
}

/// Moves one captured state back in time and loads it. False when there is nothing to load.
bool rewind_step_locked(LibretroHostInstance* host) {
    if (host->rewind_current.empty()) return false;
    if (!host->rewind_deltas.empty()) {
        auto& delta = host->rewind_deltas.back();
        xor_delta_apply(delta, host->rewind_current);
        host->rewind_used_bytes -= delta.size() + kRewindDeltaOverhead;
        host->rewind_deltas.pop_back();
    }
    host->rewind_frame_counter = 0;
    return host->syms.unserialize(host->rewind_current.data(), host->rewind_current.size());
}

/// One emulated frame with speed, rewind and run-ahead applied. Core lock held.
void run_frame_locked(LibretroHostInstance* host, double speed) {
    const uint64_t index = host->frame_index++;
    const bool fast = speed > 1.01;
    const bool slow = speed < 0.99;
    // Fast-forward shows one frame out of `skip` and stays silent; slow motion is silent too.
    const uint32_t skip = fast ? static_cast<uint32_t>(std::ceil(speed - 0.01)) : 1u;
    const bool show_video = (index % std::max<uint32_t>(1u, skip)) == 0;
    const bool play_audio = !fast && !slow;

    if (host->rewinding.load() && host->rewind_enabled.load()) {
        host->video_enabled.store(true);
        host->audio_enabled.store(false);
        if (rewind_step_locked(host)) {
            host->syms.run();
        }
        host->audio_enabled.store(true);
        return;
    }

    const uint32_t ahead = host->run_ahead_broken ? 0u : host->run_ahead_frames.load();
    if (ahead == 0 || fast) {
        host->video_enabled.store(show_video);
        host->audio_enabled.store(play_audio);
        host->syms.run();
    } else {
        // Run-ahead (single instance, like RetroArch): run the real frame hidden, save it, run
        // `ahead` frames with the same input showing only the last one, then go back.
        host->video_enabled.store(false);
        host->audio_enabled.store(play_audio);
        host->syms.run();
        const size_t size = host->syms.serialize_size();
        host->run_ahead_state.resize(size);
        if (size == 0 || !host->syms.serialize(host->run_ahead_state.data(), size)) {
            host->run_ahead_broken = true;
        } else {
            host->audio_enabled.store(false);
            for (uint32_t i = 1; i <= ahead; ++i) {
                host->video_enabled.store(i == ahead);
                host->syms.run();
            }
            if (!host->syms.unserialize(host->run_ahead_state.data(), size)) {
                host->run_ahead_broken = true;
            }
        }
    }
    host->video_enabled.store(true);
    host->audio_enabled.store(true);

    if (host->rewind_enabled.load()) {
        rewind_capture_locked(host);
    }
}

void emulation_thread_main(LibretroHostInstance* host) {
#if defined(__APPLE__)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
    using clock = std::chrono::steady_clock;

    auto next_tick = clock::now();
    auto fps_window_start = next_tick;
    uint32_t frames_in_window = 0;

    while (!host->stop_requested.load()) {
        if (host->paused.load()) {
            std::unique_lock<std::mutex> lock(host->state_mutex);
            host->state_cv.wait(lock, [host]() {
                return !host->paused.load() || host->stop_requested.load();
            });
            next_tick = clock::now();
            fps_window_start = next_tick;
            frames_in_window = 0;
            continue;
        }

        // Pre-frame hook (netplay input exchange). No core lock: it may wait for the network.
        {
            void (*pre_frame_cb)(void*) = nullptr;
            void* pre_frame_ctx = nullptr;
            {
                std::lock_guard<std::mutex> cb_lock(host->extras_cb_mutex);
                pre_frame_cb = host->pre_frame_cb;
                pre_frame_ctx = host->pre_frame_cb_context;
            }
            if (pre_frame_cb) {
                pre_frame_cb(pre_frame_ctx);
                if (host->stop_requested.load()) break;
            }
        }

        const double target_fps = host->av_info.timing.fps > 1.0 ? host->av_info.timing.fps : 60.0;
        const double speed = std::clamp(host->speed.load(), 0.25, 16.0);
        const auto frame_duration = std::chrono::duration_cast<clock::duration>(
            std::chrono::duration<double>(1.0 / (target_fps * speed))
        );

        {
            std::lock_guard<std::mutex> core_lock(host->core_mutex);
            if (!host->stop_requested.load() && host->game_loaded) {
                run_frame_locked(host, speed);

                void (*frame_cb)(void*) = nullptr;
                void* frame_cb_context = nullptr;
                {
                    std::lock_guard<std::mutex> cb_lock(host->frame_cb_mutex);
                    frame_cb = host->frame_cb;
                    frame_cb_context = host->frame_cb_context;
                }
                if (frame_cb) {
                    frame_cb(frame_cb_context);
                }
            }
        }

        ++frames_in_window;
        const auto now = clock::now();
        const double elapsed_window = std::chrono::duration<double>(now - fps_window_start).count();
        if (elapsed_window >= 0.5) {
            host->current_fps.store(static_cast<double>(frames_in_window) / elapsed_window);
            fps_window_start = now;
            frames_in_window = 0;
        }

        next_tick += frame_duration;
        if (next_tick > now) {
            std::this_thread::sleep_until(next_tick);
        } else if (now - next_tick > frame_duration * 4) {
            next_tick = now;
        }
    }
}

/// Azahar and Dolphin validate their content path with stat() (FileUtil::Exists/GetSize,
/// File::IsFile) before opening it through the libretro VFS, so they get a real path instead
/// of `csvfs://`.
bool core_needs_stat_alias(const LibretroHostInstance* host) {
    return host->core_library_path.find("KernelCoreAzahar") != std::string::npos ||
           host->core_library_path.find("KernelCoreDolphin") != std::string::npos;
}

/// Creates a sparse placeholder (no allocated blocks) sized like the remote ROM under
/// $TMPDIR/KernelPlayStream/. The VFS bridge serves every open of that path from the stream;
/// the file is removed on unload and lives in tmp so a crash never leaves ROM data behind.
std::string create_stream_alias(const LibretroHostInstance* host, const std::string& ext) {
    if (!host->params.rom_stream.get_size) return {};
    const int64_t size = host->params.rom_stream.get_size(host->params.rom_stream.context);
    if (size <= 0) return {};

    std::error_code ec;
    const char* tmp_env = std::getenv("TMPDIR");
    std::filesystem::path dir = (tmp_env && tmp_env[0]) ? std::filesystem::path(tmp_env)
                                                        : std::filesystem::temp_directory_path(ec);
    if (dir.empty()) return {};
    dir /= "KernelPlayStream";
    std::filesystem::create_directories(dir, ec);
    if (ec) return {};

    const std::filesystem::path file = dir / (sanitize_id(host->game_id) + (ext.empty() ? "" : "." + ext));
    std::filesystem::remove(file, ec);
    {
        std::ofstream placeholder(file, std::ios::binary | std::ios::trunc);
        if (!placeholder) return {};
    }
    std::filesystem::resize_file(file, static_cast<std::uintmax_t>(size), ec);
    if (ec) {
        std::filesystem::remove(file, ec);
        return {};
    }
    return file.string();
}

void cleanup_loaded_core_locked(LibretroHostInstance* host) {
    rewind_reset_locked(host);
    host->run_ahead_state.clear();
    host->run_ahead_state.shrink_to_fit();
    host->run_ahead_broken = false;
    if (host->game_loaded) {
        flush_sram_locked(host);
        // Same order as RetroArch's core_unload_game: HW context goes first, then the game.
        if (host->hw_context_live && host->hw_render.context_destroy) {
            host->hw_render.context_destroy();
        }
        host->hw_context_live = false;
        host->syms.unload_game();
        host->game_loaded = false;
    }
    if (host->core_initialized) {
        host->syms.deinit();
        host->core_initialized = false;
    }
    // The Vulkan device must die after retro_deinit and before dlclose (the negotiation
    // callbacks live inside the sub-core image).
    if (host->vulkan) {
        host->vulkan->shutdown();
        host->vulkan.reset();
    }
    host->hw_render_requested = false;
    host->hw_render = {};
    if (host->set_stream_vtable) {
        host->set_stream_vtable(nullptr);
        host->set_stream_vtable = nullptr;
    }
    host->rom_buffer.clear();
    host->rom_buffer.shrink_to_fit();
    kp_vfs_bridge_clear_active_stream();
    if (!host->stream_alias_path.empty()) {
        kp_vfs_bridge_set_stream_alias(nullptr);
        std::error_code alias_ec;
        std::filesystem::remove(host->stream_alias_path, alias_ec);
        host->stream_alias_path.clear();
    }

    if (host->subcore_handle) {
        dlclose(host->subcore_handle);
        host->subcore_handle = nullptr;
    }
}

bool resolve_need_fullpath(const LibretroHostInstance* host) {
    const std::string ext_lower = lowercase_ascii(host->rom_format);
    for (const auto& entry : host->content_overrides) {
        if (extension_matches_pipe_list(ext_lower, entry.extensions)) {
            return entry.need_fullpath;
        }
    }
    return host->sys_info.need_fullpath;
}

bool read_rom_to_memory(LibretroHostInstance* host) {
    if (!host->params.rom_stream.read || !host->params.rom_stream.get_size) {
        return false;
    }
    const int64_t size = host->params.rom_stream.get_size(host->params.rom_stream.context);
    constexpr int64_t kMaxInMemoryRomBytes = 256LL * 1024LL * 1024LL;
    if (size <= 0 || size > kMaxInMemoryRomBytes) {
        return false;
    }

    host->rom_buffer.resize(static_cast<size_t>(size));
    uint64_t offset = 0;
    const uint64_t total = static_cast<uint64_t>(size);
    while (offset < total) {
        const size_t chunk = static_cast<size_t>(std::min<uint64_t>(1024ULL * 1024ULL, total - offset));
        const int64_t n = host->params.rom_stream.read(
            host->params.rom_stream.context,
            offset,
            host->rom_buffer.data() + offset,
            chunk
        );
        if (n <= 0) {
            host->rom_buffer.clear();
            host->rom_buffer.shrink_to_fit();
            return false;
        }
        offset += static_cast<uint64_t>(n);
    }
    return true;
}

int32_t core_attach_metal_layer(KPEmulatorCoreHandle instance, void* metal_layer) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return -1;
    host->params.metal_layer = metal_layer;
    return 0;
}

int32_t core_start(KPEmulatorCoreHandle instance) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return -1;
    if (host->running.load()) return 0;

    std::error_code ec;
    if (!host->saves_dir.empty()) {
        fs::create_directories(fs::path(host->saves_dir), ec);
    }
    if (!host->system_dir.empty()) {
        fs::create_directories(fs::path(host->system_dir), ec);
    }

    if (dir_has_regular_files(host->system_dir)) {
        host->resolved_system_dir = host->system_dir;
    } else if (dir_has_regular_files(host->fallback_system_dir)) {
        host->resolved_system_dir = host->fallback_system_dir;
    } else {
        host->resolved_system_dir = !host->system_dir.empty() ? host->system_dir : host->fallback_system_dir;
    }

    host->subcore_handle = dlopen(host->core_library_path.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!host->subcore_handle) {
        std::fprintf(stderr, "[KernelLibretro] dlopen failed (%s): %s\n", host->core_library_path.c_str(), dlerror());
        return -2;
    }

    if (!host->syms.load_from(host->subcore_handle)) {
        std::fprintf(stderr, "[KernelLibretro] missing required libretro symbols in %s\n", host->core_library_path.c_str());
        dlclose(host->subcore_handle);
        host->subcore_handle = nullptr;
        return -3;
    }

    {
        std::lock_guard<std::mutex> active_lock(g_active_host_mutex);
        g_active_host = host;
    }

    kp_vfs_bridge_set_active_stream(&host->params.rom_stream);
    // Cores patched for KernelPlay (PPSSPP) read `csvfs://` paths straight from the stream.
    host->set_stream_vtable = reinterpret_cast<LibretroHostInstance::fn_set_stream_vtable_t>(
        dlsym(host->subcore_handle, "kp_ppsspp_set_stream_vtable"));
    if (host->set_stream_vtable) {
        host->set_stream_vtable(&host->params.rom_stream);
    }
    seed_curated_core_options(host);

    host->syms.get_system_info(&host->sys_info);
    host->syms.set_environment(&host_environment_callback);
    host->syms.set_video_refresh(&host_video_refresh);
    host->syms.set_audio_sample(&host_audio_sample);
    host->syms.set_audio_sample_batch(&host_audio_sample_batch);
    host->syms.set_input_poll(&host_input_poll);
    host->syms.set_input_state(&host_input_state);

    host->syms.init();
    host->core_initialized = true;

    const std::string ext = lowercase_ascii(host->rom_format);
    host->virtual_content_path = "csvfs://" + sanitize_id(host->game_id) + (ext.empty() ? "" : "." + ext);
    if (core_needs_stat_alias(host)) {
        const std::string alias = create_stream_alias(host, ext);
        if (!alias.empty()) {
            host->stream_alias_path = alias;
            host->virtual_content_path = alias;
            kp_vfs_bridge_set_stream_alias(alias.c_str());
        }
    }

    struct retro_game_info game_info{};
    game_info.path = host->virtual_content_path.c_str();
    game_info.meta = nullptr;

    const bool need_fullpath = resolve_need_fullpath(host);
    if (need_fullpath) {
        game_info.data = nullptr;
        game_info.size = 0;
    } else {
        if (!read_rom_to_memory(host)) {
            std::lock_guard<std::mutex> core_lock(host->core_mutex);
            cleanup_loaded_core_locked(host);
            std::lock_guard<std::mutex> active_lock(g_active_host_mutex);
            if (g_active_host == host) g_active_host = nullptr;
            return -4;
        }
        game_info.data = host->rom_buffer.data();
        game_info.size = host->rom_buffer.size();
    }

    if (!host->syms.load_game(&game_info)) {
        std::fprintf(stderr, "[KernelLibretro] retro_load_game returned false for %s\n", host->virtual_content_path.c_str());
        std::lock_guard<std::mutex> core_lock(host->core_mutex);
        cleanup_loaded_core_locked(host);
        std::lock_guard<std::mutex> active_lock(g_active_host_mutex);
        if (g_active_host == host) g_active_host = nullptr;
        return -5;
    }
    host->game_loaded = true;

    if (host->hw_render_requested) {
        if (!host->vulkan || !host->vulkan->init()) {
            std::fprintf(stderr, "[KernelLibretro] Vulkan (MoltenVK) init failed: %s\n",
                         host->vulkan ? host->vulkan->last_error() : "no frontend");
            std::lock_guard<std::mutex> core_lock(host->core_mutex);
            cleanup_loaded_core_locked(host);
            std::lock_guard<std::mutex> active_lock(g_active_host_mutex);
            if (g_active_host == host) g_active_host = nullptr;
            return -6;
        }
        if (host->hw_render.context_reset) {
            host->hw_render.context_reset();
        }
        host->hw_context_live = true;
    }

    if (host->syms.set_controller_port_device) {
        // Local multiplayer: players 2-4 come from extra Bluetooth controllers.
        for (unsigned port = 0; port < 4; ++port) {
            host->syms.set_controller_port_device(port, RETRO_DEVICE_JOYPAD);
        }
    }

    host->syms.get_system_av_info(&host->av_info);
    emit_av_info(host);
    load_sram_if_present(host);

    host->paused.store(false);
    host->stop_requested.store(false);
    host->running.store(true);
    host->run_thread = std::thread(&emulation_thread_main, host);
    return 0;
}

void core_pause(KPEmulatorCoreHandle instance) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !host->running.load()) return;

    {
        std::lock_guard<std::mutex> state_lock(host->state_mutex);
        host->paused.store(true);
    }
    host->state_cv.notify_all();

    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    flush_sram_locked(host);
}

void core_resume(KPEmulatorCoreHandle instance) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !host->running.load()) return;

    {
        std::lock_guard<std::mutex> state_lock(host->state_mutex);
        host->paused.store(false);
    }
    host->state_cv.notify_all();
}

void core_stop(KPEmulatorCoreHandle instance) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return;

    {
        std::lock_guard<std::mutex> state_lock(host->state_mutex);
        host->stop_requested.store(true);
        host->paused.store(false);
    }
    host->state_cv.notify_all();

    if (host->run_thread.joinable()) {
        host->run_thread.join();
    }
    host->running.store(false);
    host->current_fps.store(0.0);

    {
        std::lock_guard<std::mutex> core_lock(host->core_mutex);
        cleanup_loaded_core_locked(host);
    }

    {
        std::lock_guard<std::mutex> active_lock(g_active_host_mutex);
        if (g_active_host == host) g_active_host = nullptr;
    }
}

void core_destroy(KPEmulatorCoreHandle instance) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return;
    core_stop(instance);
    delete host;
}

int32_t core_save_state(KPEmulatorCoreHandle instance, const char* path) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !path || !host->game_loaded) return -1;

    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (!host->game_loaded) return -1;

    const size_t size = host->syms.serialize_size();
    if (size == 0) return -2;

    std::vector<uint8_t> buffer(size);
    if (!host->syms.serialize(buffer.data(), buffer.size())) {
        return -3;
    }

    std::error_code ec;
    const fs::path dst(path);
    if (dst.has_parent_path()) {
        fs::create_directories(dst.parent_path(), ec);
    }
    const fs::path tmp = fs::path(std::string(path) + ".tmp");
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return -4;
    out.write(reinterpret_cast<const char*>(buffer.data()), static_cast<std::streamsize>(buffer.size()));
    out.flush();
    if (!out) return -4;
    out.close();

    fs::rename(tmp, dst, ec);
    if (ec) {
        fs::remove(tmp, ec);
        return -5;
    }

    flush_sram_locked(host);
    return 0;
}

int32_t core_load_state(KPEmulatorCoreHandle instance, const char* path) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !path || !host->game_loaded) return -1;

    std::error_code ec;
    const fs::path src(path);
    if (!fs::exists(src, ec) || !fs::is_regular_file(src, ec)) {
        return -2;
    }

    const uintmax_t file_size = fs::file_size(src, ec);
    if (ec || file_size == 0) return -3;

    std::vector<uint8_t> buffer(static_cast<size_t>(file_size));
    std::ifstream in(src, std::ios::binary);
    if (!in) return -4;
    in.read(reinterpret_cast<char*>(buffer.data()), static_cast<std::streamsize>(buffer.size()));
    if (!in) return -4;

    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (!host->game_loaded) return -1;
    return host->syms.unserialize(buffer.data(), buffer.size()) ? 0 : -5;
}

int32_t core_save_sram(KPEmulatorCoreHandle instance) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !host->game_loaded) return 0;

    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    return flush_sram_locked(host) ? 0 : -1;
}

double core_get_current_fps(KPEmulatorCoreHandle instance) {
    const auto* host = reinterpret_cast<const LibretroHostInstance*>(instance);
    if (!host) return 0.0;
    return host->current_fps.load();
}

void core_set_core_option(KPEmulatorCoreHandle instance, const char* key, const char* value) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !key || !value) return;
    {
        std::lock_guard<std::mutex> opt_lock(host->options_mutex);
        host->core_options[key] = value;
    }
    host->options_dirty.store(true);
}

const void* core_get_memory_map(KPEmulatorCoreHandle instance) {
    const auto* host = reinterpret_cast<const LibretroHostInstance*>(instance);
    if (!host || !host->game_loaded || host->memory_descriptors.empty()) return nullptr;
    return &host->memory_map;
}

int32_t core_get_memory_region(KPEmulatorCoreHandle instance, uint32_t retro_memory_id,
                               uint8_t** out_data, size_t* out_size) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !host->game_loaded || !out_data || !out_size ||
        !host->syms.get_memory_data || !host->syms.get_memory_size) {
        return -1;
    }
    void* data = host->syms.get_memory_data(retro_memory_id);
    const size_t size = host->syms.get_memory_size(retro_memory_id);
    if (!data || size == 0) return -2;
    *out_data = static_cast<uint8_t*>(data);
    *out_size = size;
    return 0;
}

void core_set_frame_callback(KPEmulatorCoreHandle instance, void (*on_frame)(void*), void* context) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return;
    std::lock_guard<std::mutex> cb_lock(host->frame_cb_mutex);
    host->frame_cb = on_frame;
    host->frame_cb_context = on_frame ? context : nullptr;
}

// --- kernel_core_extras.h --------------------------------------------------------------------

void extras_set_speed(KPEmulatorCoreHandle instance, double multiplier) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return;
    host->speed.store(std::isfinite(multiplier) && multiplier > 0.0 ? multiplier : 1.0);
}

int32_t extras_set_rewind_enabled(KPEmulatorCoreHandle instance, int32_t enabled, uint32_t buffer_mb) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return -1;
    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (!enabled) {
        host->rewind_enabled.store(false);
        host->rewinding.store(false);
        rewind_reset_locked(host);
        return 0;
    }
    if (!host->game_loaded) return -1;
    const size_t size = host->syms.serialize_size();
    // Bigger states (PSP, 3DS...) would cost too much RAM and time per capture.
    if (size == 0 || size > 24u * 1024u * 1024u) return -1;
    host->rewind_capacity_bytes = static_cast<size_t>(std::max<uint32_t>(buffer_mb, 16u)) * 1024u * 1024u;
    // Capture often for small states, less often for big ones.
    host->rewind_interval = size <= 1024u * 1024u ? 2u : (size <= 4u * 1024u * 1024u ? 4u : 10u);
    rewind_reset_locked(host);
    host->rewind_enabled.store(true);
    return 0;
}

void extras_set_rewinding(KPEmulatorCoreHandle instance, int32_t active) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return;
    host->rewinding.store(active != 0);
}

int32_t extras_set_run_ahead(KPEmulatorCoreHandle instance, uint32_t frames) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return -1;
    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (frames == 0) {
        host->run_ahead_frames.store(0);
        return 0;
    }
    if (!host->game_loaded || host->hw_render_requested) return -1;
    const size_t size = host->syms.serialize_size();
    if (size == 0 || size > 8u * 1024u * 1024u) return -1;
    host->run_ahead_broken = false;
    host->run_ahead_frames.store(std::min<uint32_t>(frames, 4u));
    return 0;
}

int32_t extras_cheat_reset(KPEmulatorCoreHandle instance) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return -1;
    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (!host->game_loaded || !host->syms.cheat_reset) return -1;
    host->syms.cheat_reset();
    return 0;
}

int32_t extras_cheat_set(KPEmulatorCoreHandle instance, uint32_t index, int32_t enabled, const char* code) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !code) return -1;
    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (!host->game_loaded || !host->syms.cheat_set) return -1;
    host->syms.cheat_set(index, enabled != 0, code);
    return 0;
}

void extras_set_rumble_callback(
    KPEmulatorCoreHandle instance,
    void (*on_rumble)(void*, uint32_t, uint32_t, uint16_t),
    void* context
) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return;
    std::lock_guard<std::mutex> lock(host->extras_cb_mutex);
    host->rumble_cb = on_rumble;
    host->rumble_cb_context = on_rumble ? context : nullptr;
}

void extras_set_pre_frame_callback(KPEmulatorCoreHandle instance, void (*on_pre_frame)(void*), void* context) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return;
    std::lock_guard<std::mutex> lock(host->extras_cb_mutex);
    host->pre_frame_cb = on_pre_frame;
    host->pre_frame_cb_context = on_pre_frame ? context : nullptr;
}

size_t extras_copy_state(KPEmulatorCoreHandle instance, uint8_t* out_buffer, size_t capacity) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host) return 0;
    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (!host->game_loaded) return 0;
    const size_t size = host->syms.serialize_size();
    if (size == 0) return 0;
    if (!out_buffer || capacity < size) return size;
    return host->syms.serialize(out_buffer, size) ? size : 0;
}

int32_t extras_restore_state(KPEmulatorCoreHandle instance, const uint8_t* buffer, size_t size) {
    auto* host = reinterpret_cast<LibretroHostInstance*>(instance);
    if (!host || !buffer || size == 0) return -1;
    std::lock_guard<std::mutex> core_lock(host->core_mutex);
    if (!host->game_loaded) return -1;
    return host->syms.unserialize(buffer, size) ? 0 : -2;
}

} // namespace

extern "C" __attribute__((visibility("default")))
int32_t kp_core_extras(KPCoreExtras* out_extras) {
    if (!out_extras) return -1;
    out_extras->set_speed = &extras_set_speed;
    out_extras->set_rewind_enabled = &extras_set_rewind_enabled;
    out_extras->set_rewinding = &extras_set_rewinding;
    out_extras->set_run_ahead = &extras_set_run_ahead;
    out_extras->cheat_reset = &extras_cheat_reset;
    out_extras->cheat_set = &extras_cheat_set;
    out_extras->set_rumble_callback = &extras_set_rumble_callback;
    out_extras->set_pre_frame_callback = &extras_set_pre_frame_callback;
    out_extras->copy_state = &extras_copy_state;
    out_extras->restore_state = &extras_restore_state;
    return 0;
}

extern "C" __attribute__((visibility("default")))
int32_t kp_core_achievement_hooks(KPCoreAchievementHooks* out_hooks) {
    if (!out_hooks) return -1;
    out_hooks->get_memory_map = &core_get_memory_map;
    out_hooks->get_memory_region = &core_get_memory_region;
    out_hooks->set_frame_callback = &core_set_frame_callback;
    return 0;
}

extern "C" __attribute__((visibility("default")))
int32_t kp_create_emulator_core(
    const KPCoreInitParams* params,
    KPEmulatorCoreVTable* out_vtable
) {
    if (!params || !out_vtable) {
        return -1;
    }
    if (params->abi_version != KERNEL_CORE_ABI_VERSION) {
        return -2;
    }
    if (!params->core_library_path || params->core_library_path[0] == '\0') {
        return -3;
    }

    auto* host = new LibretroHostInstance();
    host->params = *params;
    host->core_library_path = params->core_library_path;
    host->game_id = params->game_id ? params->game_id : "game";
    host->rom_format = params->rom_format ? params->rom_format : "";
    host->saves_dir = params->saves_dir ? params->saves_dir : "";
    host->system_dir = params->system_files_dir ? params->system_files_dir : "";
    host->fallback_system_dir = params->fallback_system_dir ? params->fallback_system_dir : "";
    host->shader_cache_dir = params->shader_cache_dir ? params->shader_cache_dir : "";

    out_vtable->instance = reinterpret_cast<KPEmulatorCoreHandle>(host);
    out_vtable->attach_metal_layer = &core_attach_metal_layer;
    out_vtable->start = &core_start;
    out_vtable->pause = &core_pause;
    out_vtable->resume = &core_resume;
    out_vtable->stop = &core_stop;
    out_vtable->destroy = &core_destroy;
    out_vtable->save_state = &core_save_state;
    out_vtable->load_state = &core_load_state;
    out_vtable->save_sram = &core_save_sram;
    out_vtable->get_current_fps = &core_get_current_fps;
    out_vtable->set_core_option = &core_set_core_option;
    return 0;
}
