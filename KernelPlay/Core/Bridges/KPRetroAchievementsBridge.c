#include "KPRetroAchievementsBridge.h"

#include "cloud_stream_vfs.h"
#include "kernel_core_achievements.h"
#include "rc_client.h"
#include "rc_consoles.h"
#include "rc_hash.h"
#include "rc_libretro.h"
#include "rc_runtime.h"
#include "rc_runtime_types.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// MARK: - Session state (one game at a time, guarded by g_lock)

static pthread_mutex_t g_lock;
static pthread_once_t g_lock_once = PTHREAD_ONCE_INIT;

static rc_client_t* g_client = NULL;
static uint32_t g_generation = 0;
static void* g_context = NULL;
static kp_ra_http_fn g_http = NULL;
static kp_ra_event_fn g_event = NULL;
static kp_ra_status_fn g_status = NULL;

static KPEmulatorCoreHandle g_instance = NULL;
static KPCoreAchievementHooks g_hooks;
static rc_libretro_memory_regions_t g_regions;
static int g_attached = 0;
/// Who keeps the memory map alive: RetroAchievements (rc_client) and/or the local packs runtime.
enum { KP_MEM_USER_RA = 1, KP_MEM_USER_LOCAL = 2 };
static uint32_t g_mem_users = 0;

/// Local achievement packs (no server): rc_runtime evaluated on every emulated frame.
static rc_runtime_t* g_local_runtime = NULL;
static void* g_local_context = NULL;
static kp_local_ach_fn g_local_unlock = NULL;
#define KP_LOCAL_MAX_TRIGGERED 64
static uint32_t g_local_triggered[KP_LOCAL_MAX_TRIGGERED];
static uint32_t g_local_triggered_count = 0;

static void kp_ra_init_lock(void) {
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    // rc_client may call back into the server/event handlers while we already hold the lock.
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&g_lock, &attr);
    pthread_mutexattr_destroy(&attr);
}

static void kp_ra_lock(void) {
    pthread_once(&g_lock_once, kp_ra_init_lock);
    pthread_mutex_lock(&g_lock);
}

static void kp_ra_unlock(void) {
    pthread_mutex_unlock(&g_lock);
}

// MARK: - Memory

static void kp_ra_core_memory_info(uint32_t id, rc_libretro_core_memory_info_t* info) {
    info->data = NULL;
    info->size = 0;
    if (!g_instance || !g_hooks.get_memory_region) return;
    uint8_t* data = NULL;
    size_t size = 0;
    if (g_hooks.get_memory_region(g_instance, id, &data, &size) == 0) {
        info->data = data;
        info->size = size;
    }
}

static uint32_t kp_ra_read_memory(uint32_t address, uint8_t* buffer, uint32_t num_bytes, rc_client_t* client) {
    (void)client;
    if (!g_attached) return 0;
    return rc_libretro_memory_read(&g_regions, address, buffer, num_bytes);
}

static uint32_t RC_CCONV kp_local_peek(uint32_t address, uint32_t num_bytes, void* ud) {
    (void)ud;
    uint8_t buffer[4] = {0, 0, 0, 0};
    if (num_bytes > 4) num_bytes = 4;
    if (!g_attached || rc_libretro_memory_read(&g_regions, address, buffer, num_bytes) != num_bytes) return 0;
    switch (num_bytes) {
        case 1: return buffer[0];
        case 2: return (uint32_t)buffer[0] | ((uint32_t)buffer[1] << 8);
        case 3: return (uint32_t)buffer[0] | ((uint32_t)buffer[1] << 8) | ((uint32_t)buffer[2] << 16);
        default:
            return (uint32_t)buffer[0] | ((uint32_t)buffer[1] << 8) | ((uint32_t)buffer[2] << 16)
                | ((uint32_t)buffer[3] << 24);
    }
}

static void RC_CCONV kp_local_event(const rc_runtime_event_t* event) {
    if (!event || event->type != RC_RUNTIME_EVENT_ACHIEVEMENT_TRIGGERED) return;
    if (g_local_triggered_count < KP_LOCAL_MAX_TRIGGERED) {
        g_local_triggered[g_local_triggered_count++] = event->id;
    }
}

static void kp_ra_on_frame(void* context) {
    (void)context;
    kp_ra_lock();
    if (g_client && g_attached && (g_mem_users & KP_MEM_USER_RA)) {
        rc_client_do_frame(g_client);
    }
    if (g_local_runtime && g_attached && (g_mem_users & KP_MEM_USER_LOCAL)) {
        g_local_triggered_count = 0;
        rc_runtime_do_frame(g_local_runtime, kp_local_event, kp_local_peek, NULL, NULL);
        // Triggered achievements are unlocked for good: stop evaluating them.
        for (uint32_t i = 0; i < g_local_triggered_count; i++) {
            rc_runtime_deactivate_achievement(g_local_runtime, g_local_triggered[i]);
            if (g_local_unlock) g_local_unlock(g_local_context, g_local_triggered[i]);
        }
        g_local_triggered_count = 0;
    }
    kp_ra_unlock();
}

// MARK: - HTTP

typedef struct {
    rc_client_server_callback_t callback;
    void* callback_data;
    uint32_t generation;
} kp_ra_pending_request;

static void kp_ra_server_call(const rc_api_request_t* request, rc_client_server_callback_t callback,
                              void* callback_data, rc_client_t* client) {
    (void)client;
    kp_ra_pending_request* pending = (kp_ra_pending_request*)calloc(1, sizeof(kp_ra_pending_request));
    if (!pending) return;
    pending->callback = callback;
    pending->callback_data = callback_data;
    pending->generation = g_generation;

    if (!g_http) {
        rc_api_server_response_t response;
        memset(&response, 0, sizeof(response));
        response.http_status_code = KP_RA_HTTP_NETWORK_ERROR;
        callback(&response, callback_data);
        free(pending);
        return;
    }
    g_http(g_context, request->url, request->post_data, request->content_type, pending);
}

void kp_ra_http_complete(void* request, const char* body, size_t body_length, int32_t http_status) {
    kp_ra_pending_request* pending = (kp_ra_pending_request*)request;
    if (!pending) return;

    kp_ra_lock();
    if (g_client && pending->generation == g_generation && pending->callback) {
        rc_api_server_response_t response;
        memset(&response, 0, sizeof(response));
        response.body = body;
        response.body_length = body ? body_length : 0;
        response.http_status_code = http_status;
        pending->callback(&response, pending->callback_data);
    }
    kp_ra_unlock();
    free(pending);
}

// MARK: - Events

static void kp_ra_emit(const KPRAEvent* event) {
    if (g_event) g_event(g_context, event);
}

static void kp_ra_event_handler(const rc_client_event_t* event, rc_client_t* client) {
    KPRAEvent out;
    memset(&out, 0, sizeof(out));

    switch (event->type) {
        case RC_CLIENT_EVENT_ACHIEVEMENT_TRIGGERED:
            if (!event->achievement) return;
            out.type = KP_RA_EVENT_ACHIEVEMENT_UNLOCKED;
            out.achievement_id = event->achievement->id;
            out.points = event->achievement->points;
            out.title = event->achievement->title;
            out.description = event->achievement->description;
            out.badge_url = event->achievement->badge_url;
            break;
        case RC_CLIENT_EVENT_GAME_COMPLETED: {
            const rc_client_game_t* game = rc_client_get_game_info(client);
            out.type = KP_RA_EVENT_GAME_COMPLETED;
            out.title = game ? game->title : NULL;
            out.badge_url = game ? game->badge_url : NULL;
            break;
        }
        case RC_CLIENT_EVENT_SERVER_ERROR:
            out.type = KP_RA_EVENT_SERVER_ERROR;
            out.message = event->server_error ? event->server_error->error_message : NULL;
            break;
        case RC_CLIENT_EVENT_DISCONNECTED:
            out.type = KP_RA_EVENT_DISCONNECTED;
            break;
        case RC_CLIENT_EVENT_RECONNECTED:
            out.type = KP_RA_EVENT_RECONNECTED;
            break;
        case RC_CLIENT_EVENT_RESET:
            out.type = KP_RA_EVENT_RESET_REQUIRED;
            break;
        default:
            return;
    }
    kp_ra_emit(&out);
}

static void kp_ra_login_callback(int result, const char* error_message, rc_client_t* client, void* userdata) {
    (void)client;
    (void)userdata;
    if (g_status) g_status(g_context, KP_RA_STATUS_LOGIN, result, error_message);
}

static void kp_ra_load_callback(int result, const char* error_message, rc_client_t* client, void* userdata) {
    (void)client;
    (void)userdata;
    if (g_status) g_status(g_context, KP_RA_STATUS_GAME_LOADED, result, error_message);
}

// MARK: - Session

int32_t kp_ra_create(void* context, kp_ra_http_fn http, kp_ra_event_fn event, kp_ra_status_fn status,
                     int32_t hardcore) {
    kp_ra_lock();
    if (g_client) {
        rc_client_destroy(g_client);
        g_client = NULL;
    }
    g_generation++;
    g_context = context;
    g_http = http;
    g_event = event;
    g_status = status;

    g_client = rc_client_create(kp_ra_read_memory, kp_ra_server_call);
    if (!g_client) {
        kp_ra_unlock();
        return -1;
    }
    rc_client_set_event_handler(g_client, kp_ra_event_handler);
    rc_client_set_hardcore_enabled(g_client, hardcore ? 1 : 0);
    kp_ra_unlock();
    return 0;
}

static int32_t kp_mem_attach(void* instance, const void* hooks, uint32_t console_id, uint32_t user) {
    if (!instance || !hooks) return -1;
    const KPCoreAchievementHooks* core_hooks = (const KPCoreAchievementHooks*)hooks;
    if (!core_hooks->get_memory_region || !core_hooks->set_frame_callback) return -1;

    kp_ra_lock();
    if (g_attached && g_instance == (KPEmulatorCoreHandle)instance) {
        // Already mapped for the other user (RA or local packs): share it.
        g_mem_users |= user;
        kp_ra_unlock();
        return 0;
    }
    if (g_attached) {
        rc_libretro_memory_destroy(&g_regions);
        g_attached = 0;
    }
    g_instance = (KPEmulatorCoreHandle)instance;
    g_hooks = *core_hooks;
    memset(&g_regions, 0, sizeof(g_regions));

    const struct retro_memory_map* mmap = NULL;
    if (g_hooks.get_memory_map) {
        mmap = (const struct retro_memory_map*)g_hooks.get_memory_map(g_instance);
    }
    if (!rc_libretro_memory_init(&g_regions, mmap, kp_ra_core_memory_info, console_id)) {
        g_instance = NULL;
        memset(&g_hooks, 0, sizeof(g_hooks));
        kp_ra_unlock();
        return -2;
    }
    g_attached = 1;
    g_mem_users = user;
    kp_ra_unlock();

    core_hooks->set_frame_callback((KPEmulatorCoreHandle)instance, kp_ra_on_frame, NULL);
    return 0;
}

int32_t kp_ra_attach_core(void* instance, const void* hooks, uint32_t ra_console_id) {
    return kp_mem_attach(instance, hooks, ra_console_id, KP_MEM_USER_RA);
}

void kp_ra_detach_core(void) {
    kp_ra_lock();
    KPEmulatorCoreHandle instance = g_instance;
    KPCoreAchievementHooks hooks = g_hooks;
    kp_ra_unlock();

    if (instance && hooks.set_frame_callback) {
        hooks.set_frame_callback(instance, NULL, NULL);
    }

    kp_ra_lock();
    if (g_attached) {
        rc_libretro_memory_destroy(&g_regions);
    }
    g_attached = 0;
    g_mem_users = 0;
    g_instance = NULL;
    memset(&g_hooks, 0, sizeof(g_hooks));
    kp_ra_unlock();
}

/// Drops one user of the memory map; the map is released when nobody needs it anymore.
static void kp_mem_release(uint32_t user) {
    kp_ra_lock();
    g_mem_users &= ~user;
    const int last = g_mem_users == 0;
    kp_ra_unlock();
    if (last) kp_ra_detach_core();
}

void kp_ra_begin(const char* username, const char* token, const char* hash) {
    if (!username || !token || !hash) return;
    kp_ra_lock();
    if (g_client) {
        // rc_client queues the game load until the token login finishes.
        rc_client_begin_login_with_token(g_client, username, token, kp_ra_login_callback, NULL);
        rc_client_begin_load_game(g_client, hash, kp_ra_load_callback, NULL);
    }
    kp_ra_unlock();
}

void kp_ra_idle(void) {
    kp_ra_lock();
    if (g_client) rc_client_idle(g_client);
    kp_ra_unlock();
}

void kp_ra_destroy(void) {
    kp_mem_release(KP_MEM_USER_RA);
    kp_ra_lock();
    if (g_client) {
        rc_client_unload_game(g_client);
        rc_client_destroy(g_client);
        g_client = NULL;
    }
    g_generation++;
    g_http = NULL;
    g_event = NULL;
    g_status = NULL;
    g_context = NULL;
    kp_ra_unlock();
}

int32_t kp_ra_game_summary(uint32_t* out_game_id, uint32_t* out_unlocked, uint32_t* out_total,
                           uint32_t* out_points_unlocked, uint32_t* out_points_total) {
    kp_ra_lock();
    const rc_client_game_t* game = g_client ? rc_client_get_game_info(g_client) : NULL;
    if (!game || game->id == 0) {
        kp_ra_unlock();
        return 0;
    }
    rc_client_user_game_summary_t summary;
    memset(&summary, 0, sizeof(summary));
    rc_client_get_user_game_summary(g_client, &summary);
    if (out_game_id) *out_game_id = game->id;
    if (out_unlocked) *out_unlocked = summary.num_unlocked_achievements;
    if (out_total) *out_total = summary.num_core_achievements;
    if (out_points_unlocked) *out_points_unlocked = summary.points_unlocked;
    if (out_points_total) *out_points_total = summary.points_core;
    kp_ra_unlock();
    return 1;
}

void kp_ra_game_title(char* buffer, size_t buffer_size) {
    if (!buffer || buffer_size == 0) return;
    buffer[0] = '\0';
    kp_ra_lock();
    const rc_client_game_t* game = g_client ? rc_client_get_game_info(g_client) : NULL;
    if (game && game->title) {
        snprintf(buffer, buffer_size, "%s", game->title);
    }
    kp_ra_unlock();
}

// MARK: - Local achievement packs

int32_t kp_local_ach_begin(void* context, kp_local_ach_fn on_unlock) {
    kp_ra_lock();
    if (g_local_runtime) {
        rc_runtime_destroy(g_local_runtime);
        g_local_runtime = NULL;
    }
    g_local_runtime = rc_runtime_alloc();
    g_local_context = context;
    g_local_unlock = on_unlock;
    const int32_t ok = g_local_runtime ? 0 : -1;
    kp_ra_unlock();
    return ok;
}

int32_t kp_local_ach_attach_core(void* instance, const void* hooks, uint32_t console_id) {
    return kp_mem_attach(instance, hooks, console_id, KP_MEM_USER_LOCAL);
}

int32_t kp_local_ach_activate(uint32_t id, const char* trigger) {
    if (!trigger) return -1;
    kp_ra_lock();
    int32_t result = -1;
    if (g_local_runtime) {
        result = (int32_t)rc_runtime_activate_achievement(g_local_runtime, id, trigger, NULL, 0);
    }
    kp_ra_unlock();
    return result;
}

void kp_local_ach_deactivate(uint32_t id) {
    kp_ra_lock();
    if (g_local_runtime) rc_runtime_deactivate_achievement(g_local_runtime, id);
    kp_ra_unlock();
}

void kp_local_ach_reset(void) {
    kp_ra_lock();
    if (g_local_runtime) rc_runtime_reset(g_local_runtime);
    kp_ra_unlock();
}

void kp_local_ach_end(void) {
    kp_ra_lock();
    const int had_runtime = g_local_runtime != NULL;
    if (g_local_runtime) {
        rc_runtime_destroy(g_local_runtime);
        g_local_runtime = NULL;
    }
    g_local_unlock = NULL;
    g_local_context = NULL;
    const int was_user = (g_mem_users & KP_MEM_USER_LOCAL) != 0;
    kp_ra_unlock();
    if (had_runtime || was_user) kp_mem_release(KP_MEM_USER_LOCAL);
}

int32_t kp_local_ach_validate(const char* trigger) {
    if (!trigger || !*trigger) return -1;
    return (int32_t)rc_trigger_size(trigger);
}

uint32_t kp_mem_total_size(void) {
    kp_ra_lock();
    const uint32_t size = g_attached ? (uint32_t)g_regions.total_size : 0;
    kp_ra_unlock();
    return size;
}

uint32_t kp_mem_read(uint32_t address, uint8_t* buffer, uint32_t num_bytes) {
    if (!buffer || num_bytes == 0) return 0;
    kp_ra_lock();
    const uint32_t read = g_attached ? rc_libretro_memory_read(&g_regions, address, buffer, num_bytes) : 0;
    kp_ra_unlock();
    return read;
}

// MARK: - Hashing through CloudStreamVFS

typedef struct {
    int64_t position;
    int64_t size;
} kp_ra_hash_file;

static CSStreamVTable g_hash_stream;
static char g_hash_path[512];
/// RetroAchievements and the local packs may hash the same ROM at once: one hash at a time.
static pthread_mutex_t g_hash_lock = PTHREAD_MUTEX_INITIALIZER;

static void* RC_CCONV kp_ra_hash_open(const char* path_utf8) {
    if (!path_utf8 || strcmp(path_utf8, g_hash_path) != 0 || !g_hash_stream.read || !g_hash_stream.get_size) {
        return NULL;
    }
    const int64_t size = g_hash_stream.get_size(g_hash_stream.context);
    if (size <= 0) return NULL;
    kp_ra_hash_file* file = (kp_ra_hash_file*)calloc(1, sizeof(kp_ra_hash_file));
    if (!file) return NULL;
    file->size = size;
    return file;
}

static void RC_CCONV kp_ra_hash_seek(void* handle, int64_t offset, int origin) {
    kp_ra_hash_file* file = (kp_ra_hash_file*)handle;
    if (!file) return;
    int64_t base = 0;
    if (origin == SEEK_CUR) base = file->position;
    else if (origin == SEEK_END) base = file->size;
    int64_t target = base + offset;
    if (target < 0) target = 0;
    if (target > file->size) target = file->size;
    file->position = target;
}

static int64_t RC_CCONV kp_ra_hash_tell(void* handle) {
    const kp_ra_hash_file* file = (const kp_ra_hash_file*)handle;
    return file ? file->position : 0;
}

static size_t RC_CCONV kp_ra_hash_read(void* handle, void* buffer, size_t requested_bytes) {
    kp_ra_hash_file* file = (kp_ra_hash_file*)handle;
    if (!file || !buffer || requested_bytes == 0 || file->position >= file->size) return 0;
    const int64_t remaining = file->size - file->position;
    size_t length = requested_bytes;
    if ((int64_t)length > remaining) length = (size_t)remaining;
    const int64_t got = g_hash_stream.read(g_hash_stream.context, (uint64_t)file->position, buffer, length);
    if (got <= 0) return 0;
    file->position += got;
    return (size_t)got;
}

static void RC_CCONV kp_ra_hash_close(void* handle) {
    free(handle);
}

int32_t kp_ra_hash_rom(const void* stream_vtable, const char* virtual_path, uint32_t ra_console_id,
                       char out_hash[33]) {
    if (!stream_vtable || !virtual_path || !out_hash) return 0;
    out_hash[0] = '\0';

    pthread_mutex_lock(&g_hash_lock);
    g_hash_stream = *(const CSStreamVTable*)stream_vtable;
    snprintf(g_hash_path, sizeof(g_hash_path), "%s", virtual_path);

    struct rc_hash_filereader reader;
    memset(&reader, 0, sizeof(reader));
    reader.open = kp_ra_hash_open;
    reader.seek = kp_ra_hash_seek;
    reader.tell = kp_ra_hash_tell;
    reader.read = kp_ra_hash_read;
    reader.close = kp_ra_hash_close;
    rc_hash_init_custom_filereader(&reader);
    rc_hash_init_default_cdreader();

    const int ok = rc_hash_generate_from_file(out_hash, ra_console_id, g_hash_path);

    memset(&g_hash_stream, 0, sizeof(g_hash_stream));
    g_hash_path[0] = '\0';
    pthread_mutex_unlock(&g_hash_lock);
    return ok ? 1 : 0;
}
