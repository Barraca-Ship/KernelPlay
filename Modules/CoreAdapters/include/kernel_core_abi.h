#ifndef KERNEL_CORE_ABI_H
#define KERNEL_CORE_ABI_H

#include "cloud_stream_vfs.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define KERNEL_CORE_ABI_VERSION 1u

typedef struct KPEmulatorCoreInstance* KPEmulatorCoreHandle;

/// Initialization payload passed from the KernelPlay host app into an isolated dynamic
/// `.framework` core opened via `dlopen(..., RTLD_NOW | RTLD_LOCAL)`.
typedef struct {
    uint32_t abi_version;
    CSStreamVTable rom_stream;      // Injected CloudStreamVFS vtable (zero host symbol dependency)
    const char* game_id;
    const char* rom_format;
    const char* saves_dir;          // Documents/Saves/<console>/<gameId>
    const char* system_files_dir;   // Documents/SystemFiles/<console>
    const char* shader_cache_dir;   // Application Support/ShaderCache/<console>/<gameId>
    void* metal_layer;              // Optional CAMetalLayer* (__bridge void*)
    double resolution_scale;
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
