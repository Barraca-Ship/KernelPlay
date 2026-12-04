#ifndef KERNEL_CORE_ACHIEVEMENTS_H
#define KERNEL_CORE_ACHIEVEMENTS_H

#include "kernel_core_abi.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Optional achievement hooks, exported by a core `.framework` next to `kp_create_emulator_core`.
///
/// Kept outside `KPEmulatorCoreVTable` on purpose: cores that do not export the symbol (or were
/// built against an older header) keep working, and changing this header does not invalidate the
/// prebuilt Dolphin / MeloVertex caches keyed on `kernel_core_abi.h`.
typedef struct {
    /// Libretro memory map published by the core through `RETRO_ENVIRONMENT_SET_MEMORY_MAPS`
    /// (a `const struct retro_memory_map*`), or NULL when the core did not publish one.
    /// Valid while the game stays loaded.
    const void* (*get_memory_map)(KPEmulatorCoreHandle instance);

    /// `retro_get_memory_data` / `retro_get_memory_size` for a `RETRO_MEMORY_*` id.
    /// Returns 0 and fills both outputs on success, non-zero when the region does not exist.
    int32_t (*get_memory_region)(
        KPEmulatorCoreHandle instance,
        uint32_t retro_memory_id,
        uint8_t** out_data,
        size_t* out_size
    );

    /// Registers a callback invoked on the emulation thread right after every emulated frame,
    /// with the core lock held (memory is stable). Pass NULL to clear it.
    void (*set_frame_callback)(
        KPEmulatorCoreHandle instance,
        void (*on_frame)(void* context),
        void* context
    );
} KPCoreAchievementHooks;

/// Symbol name: `kp_core_achievement_hooks`. Fills `out_hooks`, returns 0 on success.
typedef int32_t (*KPGetAchievementHooksFn)(KPCoreAchievementHooks* out_hooks);

#ifdef __cplusplus
}
#endif

#endif /* KERNEL_CORE_ACHIEVEMENTS_H */
