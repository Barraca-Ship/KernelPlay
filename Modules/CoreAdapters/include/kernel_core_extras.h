#ifndef KERNEL_CORE_EXTRAS_H
#define KERNEL_CORE_EXTRAS_H

#include "kernel_core_abi.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Optional gameplay extras, exported by a core `.framework` as `kp_core_extras`.
///
/// Same rules as `kernel_core_achievements.h`: kept outside `KPEmulatorCoreVTable` so cores
/// that do not export the symbol keep working and the prebuilt core caches stay valid.
typedef struct {
    /// Emulation speed multiplier (1.0 = normal, 2.0 = fast-forward x2, 0.5 = slow motion).
    void (*set_speed)(KPEmulatorCoreHandle instance, double multiplier);

    /// Enables the in-memory rewind buffer. `buffer_mb` caps its size.
    /// Returns 0 when enabled, -1 when the core cannot serialize (or its states are too large).
    int32_t (*set_rewind_enabled)(KPEmulatorCoreHandle instance, int32_t enabled, uint32_t buffer_mb);

    /// While `active` is non-zero the game runs backwards through the rewind buffer.
    void (*set_rewinding)(KPEmulatorCoreHandle instance, int32_t active);

    /// Run-ahead frames (0 disables it). Hides the game's own input lag.
    /// Returns 0 when applied, -1 when the core cannot serialize.
    int32_t (*set_run_ahead)(KPEmulatorCoreHandle instance, uint32_t frames);

    /// `retro_cheat_reset` / `retro_cheat_set`. Returns 0 when the core supports cheats.
    int32_t (*cheat_reset)(KPEmulatorCoreHandle instance);
    int32_t (*cheat_set)(KPEmulatorCoreHandle instance, uint32_t index, int32_t enabled, const char* code);

    /// Rumble requests from the core (`RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE`).
    /// `effect`: 0 strong motor, 1 weak motor. `strength`: 0...65535. Called on the emulation thread.
    void (*set_rumble_callback)(
        KPEmulatorCoreHandle instance,
        void (*on_rumble)(void* context, uint32_t port, uint32_t effect, uint16_t strength),
        void* context
    );

    /// Callback invoked on the emulation thread right before every emulated frame, without the
    /// core lock. It may block for a short while (netplay waits there for the remote player's
    /// input). NULL clears it.
    void (*set_pre_frame_callback)(
        KPEmulatorCoreHandle instance,
        void (*on_pre_frame)(void* context),
        void* context
    );

    /// Serialized state in memory. `copy_state` copies at most `capacity` bytes into `out_buffer`
    /// and returns the state size (call with capacity 0 to query it), or 0 on failure.
    size_t (*copy_state)(KPEmulatorCoreHandle instance, uint8_t* out_buffer, size_t capacity);
    int32_t (*restore_state)(KPEmulatorCoreHandle instance, const uint8_t* buffer, size_t size);
} KPCoreExtras;

/// Symbol name: `kp_core_extras`. Fills `out_extras`, returns 0 on success.
typedef int32_t (*KPGetCoreExtrasFn)(KPCoreExtras* out_extras);

#ifdef __cplusplus
}
#endif

#endif /* KERNEL_CORE_EXTRAS_H */
