#ifndef KERNEL_CORE_ABI_H
#define KERNEL_CORE_ABI_H

#include "cloud_stream_vfs.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define KERNEL_CORE_ABI_VERSION 3u

typedef struct KPEmulatorCoreInstance* KPEmulatorCoreHandle;

/// Pixel formats matching libretro `enum retro_pixel_format`.
enum {
    KP_PIXEL_FORMAT_0RGB1555 = 0,
    KP_PIXEL_FORMAT_XRGB8888 = 1,
    KP_PIXEL_FORMAT_RGB565   = 2
};

/// Initialization payload passed from the KernelPlay host app into an isolated dynamic
/// `.framework` core opened via `dlopen(..., RTLD_NOW | RTLD_LOCAL)`.
typedef struct {
    uint32_t abi_version;
    CSStreamVTable rom_stream;          // Injected CloudStreamVFS vtable (zero host symbol dependency)
    const char* core_library_path;      // Optional sub-core dylib path (e.g. CoreMGBA.framework/CoreMGBA)
    const char* game_id;
    const char* rom_format;
    const char* saves_dir;              // Documents/Saves/<console>/<gameId>
    const char* system_files_dir;       // Documents/SystemFiles/<console>
    const char* fallback_system_dir;    // Documents/System (optional user drop directory)
    const char* shader_cache_dir;       // Application Support/ShaderCache/<console>/<gameId>
    void* metal_layer;                  // Optional CAMetalLayer* (__bridge void*)
    double resolution_scale;

    // Host media & input callbacks (isolated function pointers, zero reverse linking)
    void* callback_context;
    void (*on_video_frame)(
        void* context,
        const void* data,
        uint32_t width,
        uint32_t height,
        size_t pitch,
        uint32_t pixel_format,
        double aspect_ratio
    );
    size_t (*on_audio_samples)(
        void* context,
        const int16_t* stereo_frames,
        size_t frame_count
    );
    void (*on_av_info)(
        void* context,
        double fps,
        double sample_rate,
        uint32_t base_width,
        uint32_t base_height,
        double aspect_ratio
    );
    void (*on_input_poll)(void* context);
    int16_t (*on_input_state)(
        void* context,
        uint32_t port,
        uint32_t device,
        uint32_t index,
        uint32_t id
    );
} KPCoreInitParams;

/// Function table returned by `kp_create_emulator_core` from each isolated `.framework`.
typedef struct {
    KPEmulatorCoreHandle instance;
    int32_t (*attach_metal_layer)(KPEmulatorCoreHandle instance, void* metal_layer);
    int32_t (*start)(KPEmulatorCoreHandle instance);
    void    (*pause)(KPEmulatorCoreHandle instance);
    void    (*resume)(KPEmulatorCoreHandle instance);
    void    (*stop)(KPEmulatorCoreHandle instance);
    void    (*destroy)(KPEmulatorCoreHandle instance);
    int32_t (*save_state)(KPEmulatorCoreHandle instance, const char* file_path);
    int32_t (*load_state)(KPEmulatorCoreHandle instance, const char* file_path);
    int32_t (*save_sram)(KPEmulatorCoreHandle instance);
    double  (*get_current_fps)(KPEmulatorCoreHandle instance);
    void    (*set_core_option)(KPEmulatorCoreHandle instance, const char* key, const char* value);
} KPEmulatorCoreVTable;

/// Canonical entry point symbol exported by every Phase 3–4 emulator core `.framework`.
typedef int32_t (*KPCreateEmulatorCoreFn)(
    const KPCoreInitParams* params,
    KPEmulatorCoreVTable* out_vtable
);

#ifdef __cplusplus
}
#endif

#endif /* KERNEL_CORE_ABI_H */
