#ifndef CLOUD_STREAM_VFS_H
#define CLOUD_STREAM_VFS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define CSVFS_EXPORT
#elif defined(__GNUC__) || defined(__clang__)
#define CSVFS_EXPORT __attribute__((visibility("default")))
#else
#define CSVFS_EXPORT
#endif

// MARK: - Status & Error Codes

enum {
    CSVFS_OK = 0,
    CSVFS_ERR_INVALID_ARG = -1,
    CSVFS_ERR_IO = -2,
    CSVFS_ERR_TRANSPORT = -3,
    CSVFS_ERR_RANGE_UNSUPPORTED = -4,
    CSVFS_ERR_OUT_OF_BOUNDS = -5,
    CSVFS_ERR_CANCELLED = -6,
    CSVFS_ERR_RAM_BUDGET_EXCEEDED = -7,
    CSVFS_ERR_DISK_FULL = -8,
    CSVFS_ERR_AUTH = -9
};

// MARK: - Dependency-Injected HTTP Transport (Apple URLSession in Swift)

typedef struct {
    int32_t status_code;
    int64_t content_length;
    bool accept_ranges_bytes;
    char etag[128];
    char error_message[256];
} CSHeadResult;

typedef struct {
    int32_t status_code;
    uint64_t bytes_received;
    bool cancelled;
    char error_message[256];
} CSRangeResult;

/// Performs an HTTP HEAD (or 1-byte Range fallback probe) to verify `Content-Length` and `Accept-Ranges: bytes`.
typedef bool (*CSHttpHeadFn)(
    void* context,
    const char* url,
    CSHeadResult* out_result
);

/// Downloads inclusive byte range `[start_byte, end_byte]` into caller-owned `out_buffer` (`buffer_capacity` bytes).
typedef bool (*CSHttpFetchRangeFn)(
    void* context,
    const char* url,
    uint64_t start_byte,
    uint64_t end_byte,
    uint8_t* out_buffer,
    size_t buffer_capacity,
    CSRangeResult* out_result
);

/// Optional callback invoked on `csvfs_close` to cancel in-flight URLSession tasks immediately.
typedef void (*CSHttpCancelAllFn)(void* context);

typedef struct {
    void* context;
    CSHttpHeadFn head;
    CSHttpFetchRangeFn fetch_range;
    CSHttpCancelAllFn cancel_all;
} CSHttpTransport;

// MARK: - Open Configuration & Telemetry Structs

typedef struct {
    const char* game_id;
    const char* remote_url;
    const char* cache_root_dir;
    uint64_t disk_cache_limit_bytes;    // e.g. 3 GiB default (1–4 GiB configurable)
    uint32_t block_size_bytes;          // e.g. 4 MiB Switch, 2 MiB Wii/GC/3DS/PSP, 1 MiB retro
    uint64_t pinned_header_bytes;       // First 32–64 MiB pinned ONLY on disk (0 MB extra RAM)
    uint32_t max_ram_buffer_bytes;      // Strict RAM ceiling: 12 MiB (Switch/6 GB), 24 MiB mid-tier
    uint32_t max_concurrent_downloads;  // Strict concurrency cap: 2–3 simultaneous blocks
    uint32_t read_ahead_blocks;         // Asynchronous low-priority lookahead blocks (default 2)
    uint64_t known_remote_size_bytes;   // 0 = resolve via transport->head()
} CSOpenOptions;

typedef struct {
    uint64_t remote_size_bytes;
    uint64_t disk_cache_used_bytes;
    uint64_t disk_cache_limit_bytes;
    uint64_t pinned_header_bytes;
    uint32_t cached_block_count;
    uint32_t evicted_block_count;
    uint64_t cache_hits;
    uint64_t cache_misses;
    double cache_hit_rate;
    double instant_speed_mbps;
    uint32_t active_downloads;
    uint64_t ram_buffer_used_bytes;
    uint64_t ram_buffer_limit_bytes;
    uint64_t lru_index_ram_bytes;
    uint64_t read_ahead_completed;
    uint64_t read_ahead_cancelled;
    uint64_t total_http_requests;
} CSTelemetry;

typedef struct CSVFSInstance* CSVFSHandle;

// MARK: - Isolated Dynamic Core VTable (Zero Cross-Framework Symbol Dependencies under dlopen RTLD_LOCAL)

/// Read-only stream function table injected into dynamically loaded `.framework` emulator cores.
/// Cores invoke function pointers through `context` without linking against `csvfs_*` symbols.
typedef struct {
    void* context;
    int64_t (*read)(void* context, uint64_t offset, void* dest, size_t length);
    int64_t (*get_size)(void* context);
    uint32_t (*get_block_size)(void* context);
    int32_t (*get_telemetry)(void* context, CSTelemetry* out_telemetry);
} CSStreamVTable;

// MARK: - C ABI Functions (Thread-Safe, Ready for Swift, C++ Cores & C# P/Invoke)

CSVFS_EXPORT CSVFSHandle csvfs_open(
    const CSOpenOptions* options,
    const CSHttpTransport* transport,
    int32_t* out_error
);

CSVFS_EXPORT void csvfs_close(CSVFSHandle handle);

/// Deletes `<cache_root_dir>/<game_id>` (or the entire `<cache_root_dir>` if `game_id == NULL`),
/// guaranteeing 0 bytes of ROM blocks remain on disk.
CSVFS_EXPORT int32_t csvfs_purge_cache(
    const char* cache_root_dir,
    const char* game_id
);

/// Thread-safe random-access read. Returns bytes read (>= 0) or negative CSVFS_ERR_* code.
CSVFS_EXPORT int64_t csvfs_read(
    CSVFSHandle handle,
    uint64_t offset,
    void* dest,
    size_t length
);

CSVFS_EXPORT int64_t csvfs_get_size(CSVFSHandle handle);

CSVFS_EXPORT uint32_t csvfs_get_block_size(CSVFSHandle handle);

CSVFS_EXPORT int32_t csvfs_prefetch_header(
    CSVFSHandle handle,
    uint64_t header_bytes
);

CSVFS_EXPORT int32_t csvfs_get_telemetry(
    CSVFSHandle handle,
    CSTelemetry* out_telemetry
);

CSVFS_EXPORT void csvfs_handle_memory_warning(CSVFSHandle handle);

/// Builds an isolated `CSStreamVTable` bound to `handle` for injection into `dlopen(..., RTLD_LOCAL)` cores.
CSVFS_EXPORT CSStreamVTable csvfs_make_vtable(CSVFSHandle handle);

#ifdef __cplusplus
}
#endif

#endif /* CLOUD_STREAM_VFS_H */
