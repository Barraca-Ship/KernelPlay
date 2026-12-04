#ifndef KP_RETRO_ACHIEVEMENTS_BRIDGE_H
#define KP_RETRO_ACHIEVEMENTS_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Thin C layer over rcheevos `rc_client` for Swift. One game session at a time.
/// Opaque pointers keep rcheevos / libretro types out of the Swift bridging header.

enum {
    KP_RA_EVENT_ACHIEVEMENT_UNLOCKED = 1,
    KP_RA_EVENT_GAME_COMPLETED = 2,
    KP_RA_EVENT_SERVER_ERROR = 3,
    KP_RA_EVENT_DISCONNECTED = 4,
    KP_RA_EVENT_RECONNECTED = 5,
    KP_RA_EVENT_RESET_REQUIRED = 6
};

enum {
    KP_RA_STATUS_LOGIN = 1,
    KP_RA_STATUS_GAME_LOADED = 2
};

enum {
    /// Pass as `http_status` to `kp_ra_http_complete` when the request never reached the server
    /// (rcheevos RC_API_SERVER_RESPONSE_RETRYABLE_CLIENT_ERROR).
    KP_RA_HTTP_NETWORK_ERROR = -2
};

typedef struct {
    int32_t type;
    uint32_t achievement_id;
    uint32_t points;
    const char* title;
    const char* description;
    const char* badge_url;
    const char* message;
} KPRAEvent;

/// Performs an HTTP request for rc_client. `post_data` NULL means GET. Answer with
/// `kp_ra_http_complete(request, ...)` exactly once, from any thread.
typedef void (*kp_ra_http_fn)(void* context, const char* url, const char* post_data,
                              const char* content_type, void* request);
/// Fired on the emulation thread or an HTTP thread; copy strings before returning.
typedef void (*kp_ra_event_fn)(void* context, const KPRAEvent* event);
/// `status` is KP_RA_STATUS_*; `result` is an rc_error code (0 = OK).
typedef void (*kp_ra_status_fn)(void* context, int32_t status, int32_t result, const char* message);

/// Creates the rc_client session. Returns 0 on success.
int32_t kp_ra_create(void* context, kp_ra_http_fn http, kp_ra_event_fn event, kp_ra_status_fn status,
                     int32_t hardcore);

/// Maps the core memory for `ra_console_id` and starts per-frame processing.
/// `instance` is a KPEmulatorCoreHandle and `hooks` a `const KPCoreAchievementHooks*`.
/// Returns 0 on success, -1 bad args, -2 when the core exposes no readable memory.
int32_t kp_ra_attach_core(void* instance, const void* hooks, uint32_t ra_console_id);

/// Stops per-frame processing and forgets the core memory. Call before the core is destroyed.
void kp_ra_detach_core(void);

/// Hashes the ROM through the CloudStream vtable (a `const CSStreamVTable*`, copied) using
/// rc_hash, served under `virtual_path` (its extension selects the hash method).
/// Blocking: call off the main thread. Writes 33 bytes into `out_hash`. Returns 1 on success.
int32_t kp_ra_hash_rom(const void* stream_vtable, const char* virtual_path, uint32_t ra_console_id,
                       char out_hash[33]);

/// Logs in with the stored token and loads the game identified by `hash`.
void kp_ra_begin(const char* username, const char* token, const char* hash);

void kp_ra_http_complete(void* request, const char* body, size_t body_length, int32_t http_status);

/// Keeps the session alive (pings, retries) while emulation is paused.
void kp_ra_idle(void);

/// Unloads the game and destroys the session. Pending HTTP answers are dropped.
void kp_ra_destroy(void);

/// Summary of the loaded game. Returns 0 when no game is loaded.
int32_t kp_ra_game_summary(uint32_t* out_game_id, uint32_t* out_unlocked, uint32_t* out_total,
                           uint32_t* out_points_unlocked, uint32_t* out_points_total);

/// Title of the loaded game copied into `buffer` (empty when none).
void kp_ra_game_title(char* buffer, size_t buffer_size);

// MARK: - Local achievement packs (no account, no server)
//
// Achievements bundled with the app or imported by the user, written in the rcheevos condition
// syntax and evaluated on-device with rc_runtime. They share the memory map with rc_client, so
// both can run at the same time.

/// Fired on the emulation thread when a local achievement triggers (it is deactivated first).
typedef void (*kp_local_ach_fn)(void* context, uint32_t achievement_id);

/// Creates (or recreates) the local runtime. Returns 0 on success.
int32_t kp_local_ach_begin(void* context, kp_local_ach_fn on_unlock);

/// Maps the core memory for `console_id` (rcheevos console id), same contract as
/// `kp_ra_attach_core`. Returns 0 on success, -1 bad args, -2 no readable memory yet.
int32_t kp_local_ach_attach_core(void* instance, const void* hooks, uint32_t console_id);

/// Starts evaluating `trigger` under `id`. Returns 0 (RC_OK) or a negative rc_error code.
int32_t kp_local_ach_activate(uint32_t id, const char* trigger);
void kp_local_ach_deactivate(uint32_t id);

/// Resets hit counts and delta values, e.g. after a save state was loaded.
void kp_local_ach_reset(void);

/// Destroys the local runtime and releases its hold on the memory map.
void kp_local_ach_end(void);

/// Parses `trigger` without activating it. Returns its size (> 0) or a negative rc_error code.
int32_t kp_local_ach_validate(const char* trigger);

/// Size of the mapped memory (rcheevos address space), 0 when nothing is mapped.
uint32_t kp_mem_total_size(void);

/// Copies `num_bytes` starting at `address` (rcheevos address space). Returns the bytes read.
uint32_t kp_mem_read(uint32_t address, uint8_t* buffer, uint32_t num_bytes);

#ifdef __cplusplus
}
#endif

#endif /* KP_RETRO_ACHIEVEMENTS_BRIDGE_H */
